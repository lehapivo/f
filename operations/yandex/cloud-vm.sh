#!/usr/bin/env bash
set -euo pipefail
umask 077

[[ $# == 2 || $# == 3 ]] || { echo 'Usage: bash cloud-vm.sh FOLDER_ID NETWORK_ID [IMAGE_ID]' >&2; exit 2; }
folder=$1
network=$2
repo=lehapivo/f
name=autoservice-pr9-backends
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

say() { printf '%s\n' "$*"; }
die() { say "$*" >&2; exit 1; }
for program in yc jq curl python3; do
    command -v "$program" >/dev/null || die "Missing command: $program"
done

ensure_github() {
    if ! command -v gh >/dev/null; then
        local arch hash archive
        case "$(uname -m)" in
            x86_64) arch=amd64; hash=a476449fa9625413c54a3734eded62e9e480e49f421ff08e7f3b3879c059a033 ;;
            aarch64) arch=arm64; hash=5e8a0c51e1a8345f36bd0b8bb88604b6a5388df16f3ab3e3b9b6d794fa223a67 ;;
            *) die "Unsupported Cloud Shell architecture: $(uname -m)" ;;
        esac
        archive="gh_2.106.0_linux_$arch"
        curl -fsSL "https://github.com/cli/cli/releases/download/v2.106.0/$archive.tar.gz" -o "$work/gh.tar.gz"
        (cd "$work" && printf '%s  gh.tar.gz\n' "$hash" | sha256sum -c - && tar -xzf gh.tar.gz)
        export PATH="$work/$archive/bin:$PATH"
    fi
    if ! gh auth status --hostname github.com >/dev/null 2>&1; then
        export GH_CONFIG_DIR="${GH_CONFIG_DIR:-$work/gh-config}"
        GH_BROWSER=true gh auth login --hostname github.com --web --git-protocol https --skip-ssh-key
    fi
    [[ "$(gh api user --jq .login)" == lehapivo ]] || die 'Sign in to GitHub as lehapivo.'
    local names required
    names=$(gh secret list -R "$repo" --json name --jq '.[].name')
    for required in YC_KEYS YC_REGISTRY_ID YC_FOLDER_ID YC_CONTAINER_NAME YC_SA_ID; do
        if ! grep -Fxq "$required" <<<"$names"; then
            say 'Completing the GitHub secrets. Press Enter at the two database URL prompts.'
            curl -fsSL 'https://raw.githubusercontent.com/lehapivo/f/e32f0973992a09476e9fca018c5aa88f2fb9f7ad/operations/yandex/bootstrap.sh' \
                -o "$work/bootstrap.sh"
            bash "$work/bootstrap.sh" "$folder" "$network"
            break
        fi
    done
}

resource_id() {
    local resource_name=$1
    shift
    yc "$@" list --folder-id "$folder" --format json |
        jq -r --arg name "$resource_name" \
            '.[] | select(.name == $name) |
             if .labels.project == "autoservice-pr9" then .id
             else error("A resource with this name belongs to another setup") end'
}

yc resource-manager folder get "$folder" --format json >/dev/null
subnet_choices=$(yc vpc subnet list --folder-id "$folder" --format json |
    jq -er --arg net "$network" '
        [.[] | select(.network_id == $net)] | group_by(.zone_id) | map(.[0])
        | sort_by(if .zone_id == "ru-central1-d" then 0
                  elif .zone_id == "ru-central1-a" then 2 else 1 end, .zone_id)
        | .[] | [.zone_id, .id] | @tsv
    ') || die "No subnets found for network $network."
vm_id=$(resource_id "$name" compute instance)
failed_vm=
if [[ -n "$vm_id" && "${AUTOSERVICE_REPLACE_FAILED:-}" == yes ]]; then
    serial=$(yc compute instance get-serial-port-output "$vm_id" --port 1)
    if grep -Fq 'AUTOSERVICE_BACKENDS_READY' <<<"$serial" ||
       ! grep -Fq 'AUTOSERVICE_BACKENDS_FAILED' <<<"$serial"; then
        die "VM $vm_id has no confirmed bootstrap failure. It was left unchanged."
    fi
    failed_vm=$vm_id
    vm_id=
fi
read_image() {
    local candidate
    candidate=$(yc compute image get --id "$1" --format json 2>/dev/null) || return 1
    jq -ec '
        select((.id | type) == "string" and
            (.status // "READY") == "READY" and
            (.os.type // "LINUX") == "LINUX" and
            ((.min_disk_size // .size // 0) | tonumber) <= 16106127360)
    ' <<<"$candidate"
}

if [[ -z "$vm_id" ]]; then
    selected=
    catalog='[]'
    if [[ -n "${3:-}" ]]; then
        selected=$(read_image "$3") || die "Image $3 is unavailable or needs a boot disk larger than 15 GB."
    else
        if catalog=$(yc compute image list --folder-id standard-images --limit 1000 --format json); then
            preferred='["ubuntu-2404-lts","ubuntu-2404-lts-oslogin","ubuntu-24-04-lts","ubuntu-24-04-lts-oslogin","ubuntu-2204-lts","ubuntu-2204-lts-oslogin","ubuntu-22-04-lts","ubuntu-22-04-lts-oslogin"]'
            selected=$(jq -ec --argjson preferred "$preferred" '
                [ .[]? | select((.status // "READY") == "READY") |
                  select(((.min_disk_size // .size // 0) | tonumber) <= 16106127360) ]
                | sort_by(.created_at) | reverse as $available
                | first($preferred[] as $family | $available[] | select(.family == $family))
            ' <<<"$catalog") || selected=
        fi
        if [[ -z "$selected" ]]; then
            say 'Trying published Ubuntu images by ID.'
            for candidate in fd8u4slqk48lj887qjad fd849rcpqs7mf5d38vg5 fd8q6gfc9v3vfhj3jmg1; do
                if selected=$(read_image "$candidate"); then break; fi
            done
        fi
        if [[ -z "$selected" ]]; then
            say 'Ubuntu families returned by the Compute Cloud catalog:' >&2
            [[ -z "$catalog" ]] || jq -r '[.[]? | .family // empty | select(startswith("ubuntu-"))] | unique[]' <<<"$catalog" >&2
            die 'No compatible image resolved. Choose Ubuntu in Compute Cloud and pass its image ID as the third argument.'
        fi
    fi
    image=$(jq -er .id <<<"$selected")
    say "Selected Ubuntu image: $(jq -er '.family // .name // .id' <<<"$selected") ($image)"
fi
ensure_github
say 'Preparing the VM security group and Lockbox credentials.'
group=$(resource_id "$name" vpc security-group)
if [[ -z "$group" ]]; then
    group=$(yc vpc security-group create --name "$name" --labels project=autoservice-pr9 \
        --folder-id "$folder" --network-id "$network" \
        --rule 'direction=ingress,protocol=tcp,port=5432,v4-cidrs=[198.19.0.0/16]' \
        --rule 'direction=ingress,protocol=tcp,port=5672,v4-cidrs=[198.19.0.0/16]' \
        --rule 'direction=egress,protocol=any,from-port=0,to-port=65535,v4-cidrs=[0.0.0.0/0]' --format json | jq -er .id)
fi
[[ "$(yc vpc security-group get "$group" --format json | jq -er .network_id)" == "$network" ]] ||
    die 'The existing security group is in a different network.'

account=$(resource_id autoservice-pr9-backends-boot iam service-account)
if [[ -z "$account" ]]; then
    account=$(yc iam service-account create --name autoservice-pr9-backends-boot \
        --labels project=autoservice-pr9 --folder-id "$folder" --format json | jq -er .id)
fi
secret=$(resource_id autoservice-pr9-backends-credentials lockbox secret)
if [[ -z "$secret" ]]; then
    [[ -z "$vm_id" && -z "$failed_vm" ]] || die 'The existing VM is missing its original Lockbox secret.'
    secret=$(
        python3 -c 'import json,secrets; print(json.dumps([{"key": k,"text_value":secrets.token_hex(24)} for k in ("pg_admin","pg_app","rabbit_app")]))' |
            yc lockbox secret create --name autoservice-pr9-backends-credentials \
                --labels project=autoservice-pr9 --folder-id "$folder" --payload - --format json | jq -er .id
    )
fi
yc lockbox secret add-access-binding "$secret" --role lockbox.payloadViewer \
    --service-account-id "$account" >/dev/null

if [[ -z "$vm_id" ]]; then
    cat > "$work/init.sh" <<'VM'
#!/usr/bin/env bash
set -euo pipefail
umask 077
trap 'printf "Autoservice setup failed at line %s.\n" "$LINENO" >&2; printf "%s\n" AUTOSERVICE_BACKENDS_FAILED >/dev/ttyS0' ERR

root=/opt/autoservice-pr9
install -d -m 0700 /opt/autoservice-pr9
secret=$(cat /etc/autoservice-pr9-secret-id)
for ((i=1; i<=24; i++)); do
    if token=$(curl -fsS --noproxy '*' --max-time 8 -H 'Metadata-Flavor: Google' \
        http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token | jq -er .access_token) &&
       payload=$(curl -fsS --max-time 15 -H "Authorization: Bearer $token" \
        "https://payload.lockbox.api.cloud.yandex.net/lockbox/v1/secrets/$secret/payload"); then
        break
    fi
    sleep 5
done
get_value() {
    jq -er --arg key "$1" '.entries[] | select(.key == $key) | .textValue | select(test("^[a-f0-9]{48}$"))' <<<"$payload"
}
[[ -n "${payload:-}" ]] || { echo 'Lockbox payload is unavailable.' >&2; false; }
pg_admin=$(get_value pg_admin)
pg_app=$(get_value pg_app)
rabbit_app=$(get_value rabbit_app)
echo 'Lockbox credentials verified. Preparing the database and broker.'
unset token payload

cat > "$root/pg-hba.conf" <<'HBA'
local all postgres peer
host clients autoservice 127.0.0.1/32 scram-sha-256
host clients autoservice 198.19.0.0/16 scram-sha-256
HBA
chmod 644 "$root/pg-hba.conf"
printf 'POSTGRES_DB=clients\nPOSTGRES_PASSWORD=%s\n' "$pg_admin" > "$root/postgres.env"
printf "CREATE ROLE autoservice LOGIN PASSWORD '%s';\nALTER DATABASE clients OWNER TO autoservice;\n" \
    "$pg_app" > "$root/init.sql"
pg_uid=$(docker run --rm --network none --entrypoint id postgres:16-alpine -u postgres)
chown "$pg_uid" "$root/init.sql"
chmod 400 "$root/init.sql"

printf 'RABBITMQ_DEFAULT_USER=autoservice\nRABBITMQ_DEFAULT_VHOST=autoservice\nRABBITMQ_DEFAULT_PASS=%s\n' \
    "$rabbit_app" > "$root/rabbitmq.env"

docker run -d --name autoservice-pr9-postgres --restart unless-stopped --network host --memory 768m \
    --env-file "$root/postgres.env" -v autoservice-pr9-pgdata:/var/lib/postgresql/data \
    -v "$root/pg-hba.conf:/etc/autoservice-pg-hba.conf:ro" \
    -v "$root/init.sql:/docker-entrypoint-initdb.d/10-autoservice.sql:ro" postgres:16-alpine \
    -c listen_addresses=0.0.0.0 -c hba_file=/etc/autoservice-pg-hba.conf -c password_encryption=scram-sha-256
docker run -d --name autoservice-pr9-rabbitmq --restart unless-stopped --network host --memory 1g \
    --env-file "$root/rabbitmq.env" -e RABBITMQ_NODENAME=rabbit@localhost \
    -v autoservice-pr9-rabbitdata:/var/lib/rabbitmq rabbitmq:4.2-alpine

for ((i=1; i<=60; i++)); do
    if docker exec --env "PGPASSWORD=$pg_app" autoservice-pr9-postgres \
        psql -h 127.0.0.1 -U autoservice -d clients -qAt -c 'select 1' >/dev/null 2>&1 &&
       docker exec autoservice-pr9-rabbitmq rabbitmqctl authenticate_user autoservice "$rabbit_app" >/dev/null 2>&1; then
        docker exec autoservice-pr9-rabbitmq rabbitmqctl set_user_tags autoservice >/dev/null
        printf '%s\n' AUTOSERVICE_BACKENDS_READY | tee /dev/ttyS0
        exit 0
    fi
    sleep 3
done
printf '%s\n' AUTOSERVICE_BACKENDS_FAILED | tee /dev/ttyS0 >&2
exit 1
VM
    {
        cat <<CONFIG
#cloud-config
package_update: true
packages: [ca-certificates, curl, jq, docker.io]
write_files:
  - path: /etc/autoservice-pr9-secret-id
    owner: root:root
    permissions: '0600'
    content: '$secret'
  - path: /usr/local/sbin/autoservice-pr9-init
    owner: root:root
    permissions: '0700'
    encoding: b64
CONFIG
        printf '    content: %s\n' "$(base64 -w 0 "$work/init.sh")"
        printf '%s\n' 'runcmd:' '  - [/usr/local/sbin/autoservice-pr9-init]'
    } > "$work/cloud-init.yaml"
    if [[ -n "$failed_vm" ]]; then
        say "Stopping the failed VM $failed_vm and retaining its disk."
        status=$(yc compute instance get "$failed_vm" --format json | jq -er .status)
        if [[ "$status" != STOPPED ]]; then
            yc compute instance stop "$failed_vm" >/dev/null
        fi
        old_name="$name-failed-${failed_vm: -6}"
        yc compute instance update "$failed_vm" --new-name "$old_name" >/dev/null
        say "The old VM was retained as $old_name."
    fi
    vm_hostname="$name-$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
    while IFS=$'\t' read -r zone subnet; do
        say "Creating one VM in $zone (2 vCPU at 20%, 2 GB RAM, 15 GB HDD)."
        if yc compute instance create --name "$name" --hostname "$vm_hostname" \
            --folder-id "$folder" --zone "$zone" --labels project=autoservice-pr9 \
            --platform standard-v3 --cores 2 --core-fraction 20 --memory 2 \
            --create-boot-disk "image-id=$image,size=15,type=network-hdd" \
            --network-interface "subnet-id=$subnet,nat-ip-version=ipv4,security-group-ids=$group" \
            --service-account-id "$account" --metadata-from-file "user-data=$work/cloud-init.yaml" \
            --format json >"$work/create.json" 2>"$work/create.stderr"; then
            vm_id=$(jq -er .id "$work/create.json")
            break
        fi
        if grep -Fq 'The limit on total size of network-hdd disks has exceeded for zone' "$work/create.stderr"; then
            say "HDD quota exhausted in $zone. Trying another subnet."
        else
            cat "$work/create.stderr" >&2
            die "VM creation failed in $zone."
        fi
    done <<<"$subnet_choices"
    [[ -n "$vm_id" ]] || die 'No subnet has available quota for a 15 GB HDD.'
fi

say "VM ID: $vm_id. Waiting for PostgreSQL and RabbitMQ to accept authenticated connections."
ready=false
for ((i=1; i<=90; i++)); do
    out=$(yc compute instance get-serial-port-output "$vm_id" --port 1 2>/dev/null || true)
    if grep -Eq '^[[:space:]]*AUTOSERVICE_BACKENDS_READY[[:space:]]*$' <<<"$out"; then ready=true; break; fi
    if grep -Fq 'AUTOSERVICE_BACKENDS_FAILED' <<<"$out"; then break; fi
    sleep 10
done
[[ "$ready" == true ]] || die "VM $vm_id did not report readiness. Check its serial output in Compute Cloud."

vm=$(yc compute instance get "$vm_id" --format json)
ip=$(jq -er '.network_interfaces[0].primary_v4_address.address' <<<"$vm")
if jq -e '.network_interfaces[0].primary_v4_address.one_to_one_nat.address != null' <<<"$vm" >/dev/null; then
    yc compute instance remove-one-to-one-nat "$vm_id" --network-interface-index 0 >/dev/null ||
        say "The temporary public IP could not be removed from VM $vm_id."
fi
pg_app=$(yc lockbox payload get "$secret" --key pg_app)
rabbit_app=$(yc lockbox payload get "$secret" --key rabbit_app)
[[ "$pg_app" =~ ^[a-f0-9]{48}$ && "$rabbit_app" =~ ^[a-f0-9]{48}$ ]] ||
    die 'The Lockbox passwords do not match the initialized VM format.'
printf 'postgresql://autoservice:%s@%s:5432/clients' "$pg_app" "$ip" | gh secret set ENV_POSTGRES_URL -R "$repo"
printf 'amqp://autoservice:%s@%s:5672/autoservice' "$rabbit_app" "$ip" | gh secret set ENV_AMQP_URL -R "$repo"
gh variable set YC_NETWORK_ID -R "$repo" --body "$network"
gh variable set AUTOSERVICE_DEPLOY_YC -R "$repo" --body true
say "AUTOSERVICE CLOUD READY ($vm_id, $ip)"
