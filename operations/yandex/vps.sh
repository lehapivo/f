#!/usr/bin/env bash
set -euo pipefail
umask 077

root=/opt/autoservice-pr9-vps
postgres_name=autoservice-pr9-postgres
rabbit_name=autoservice-pr9-rabbitmq
postgres_image=postgres:16-alpine
rabbit_image=rabbitmq:4.2-alpine
certbot_image=certbot/certbot:v5.10.0
pg_port=55432
amqp_port=15671
label=io.autoservice.pr9.vps

die() { printf '%s\n' "$*" >&2; exit 1; }

[[ $(id -u) == 0 ]] || die 'Run this script as root.'
for program in docker openssl ss systemctl; do
    command -v "$program" >/dev/null || die "Required command missing: $program"
done
docker info >/dev/null

is_ours() {
    [[ "$(docker inspect --type container --format "{{index .Config.Labels \"$label\"}}" "$1" 2>/dev/null)" == yes ]]
}

check_port() {
    [[ -z "$(ss -H -ltn "sport = :$1")" ]] || die "TCP port $1 is in use."
}

config_exists() {
    [[ -s "$root/public-ip" && -s "$root/postgres.env" && -s "$root/rabbitmq.env" && -s "$root/postgres-init.sql" &&
       -s "$root/postgres-url" && -s "$root/amqp-url" ]] \
        || die "Incomplete settings in $root."
}

certbot() {
    check_port 80
    docker run --rm --publish 0.0.0.0:80:80 \
        --mount "type=bind,src=$root/acme,dst=/etc/letsencrypt" \
        "$certbot_image" "$@"
}

copy_certificate() {
    local source="$root/acme/live/autoservice-pr9"
    local pg_uid rabbit_uid
    pg_uid=$(docker run --rm --network none --entrypoint id "$postgres_image" -u postgres)
    rabbit_uid=$(docker run --rm --network none --entrypoint id "$rabbit_image" -u rabbitmq)
    install -d -m 0755 "$root/pg-tls" "$root/rabbit-tls"
    install -m 0644 "$source/fullchain.pem" "$root/pg-tls/server.pem"
    install -m 0644 "$source/fullchain.pem" "$root/rabbit-tls/server.pem"
    install -m 0600 -o "$pg_uid" "$source/privkey.pem" "$root/pg-tls/server.key"
    install -m 0600 -o "$rabbit_uid" "$source/privkey.pem" "$root/rabbit-tls/server.key"
}

wait_for_services() {
    local public_ip
    public_ip=$(cat "$root/public-ip")
    for _ in $(seq 1 60); do
        if docker exec --user postgres "$postgres_name" pg_isready -q -U postgres -d clients && \
           docker exec "$rabbit_name" rabbitmq-diagnostics -q ping >/dev/null 2>&1 && \
           timeout 5 openssl s_client -brief -starttls postgres \
                -connect "127.0.0.1:$pg_port" -verify_ip "$public_ip" -verify_return_error </dev/null >/dev/null 2>&1 && \
           timeout 5 openssl s_client -brief \
                -connect "127.0.0.1:$amqp_port" -verify_ip "$public_ip" -verify_return_error </dev/null >/dev/null 2>&1; then
            return
        fi
        sleep 2
    done
    die 'PostgreSQL or RabbitMQ failed the startup and TLS checks. Check docker ps and the service logs.'
}

install_timer() {
    cat >/etc/systemd/system/autoservice-pr9-tls.service <<'EOF'
[Unit]
Description=Renew Autoservice PR9 VPS TLS certificate
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/opt/autoservice-pr9-vps/manage.sh renew
EOF
    cat >/etc/systemd/system/autoservice-pr9-tls.timer <<'EOF'
[Unit]
Description=Check Autoservice PR9 VPS TLS certificate twice daily

[Timer]
OnCalendar=*-*-* 04,16:00:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemd-analyze verify /etc/systemd/system/autoservice-pr9-tls.service /etc/systemd/system/autoservice-pr9-tls.timer
    systemctl daemon-reload
    systemctl enable --now autoservice-pr9-tls.timer
}

install_services() {
    local public_ip=$1 email=$2 pg_pw rabbit_pw init_uid
    [[ "$public_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die 'Enter the public IPv4 address shown in the VPS provider panel.'
    local -a octets
    local octet
    IFS=. read -r -a octets <<<"$public_ip"
    for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || die 'The IPv4 address is invalid.'
    done
    [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || die 'Enter an email address for the Certbot account.'
    local name
    for name in "$postgres_name" "$rabbit_name"; do
        if docker inspect --type container "$name" >/dev/null 2>&1; then
            is_ours "$name" || die "An unrelated Docker container already uses the name $name."
        fi
    done
    is_ours "$postgres_name" || check_port "$pg_port"
    is_ours "$rabbit_name" || check_port "$amqp_port"
    check_port 80

    install -d -m 0700 "$root" "$root/acme"
    if [[ -e "$root/public-ip" ]]; then
        [[ "$(cat "$root/public-ip")" == "$public_ip" ]] || die "This installation already has a different IPv4 address."
        config_exists
    else
        if is_ours "$postgres_name" || is_ours "$rabbit_name"; then
            die "Existing Autoservice containers require the original settings in $root."
        fi
        pg_pw=$(openssl rand -hex 24)
        rabbit_pw=$(openssl rand -hex 24)
        printf 'POSTGRES_DB=clients\nPOSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 24)" >"$root/postgres.env"
        printf "CREATE ROLE autoservice LOGIN PASSWORD '%s';\nALTER DATABASE clients OWNER TO autoservice;\n" \
            "$pg_pw" >"$root/postgres-init.sql"
        printf 'RABBITMQ_DEFAULT_USER=autoservice\nRABBITMQ_DEFAULT_PASS=%s\nRABBITMQ_DEFAULT_VHOST=autoservice\n' \
            "$rabbit_pw" >"$root/rabbitmq.env"
        printf 'postgresql://autoservice:%s@%s:%s/clients?sslmode=verify-full&sslrootcert=/etc/ssl/certs/ca-certificates.crt\n' \
            "$pg_pw" "$public_ip" "$pg_port" >"$root/postgres-url"
        printf 'amqps://autoservice:%s@%s:%s/autoservice\n' \
            "$rabbit_pw" "$public_ip" "$amqp_port" >"$root/amqp-url"
        printf '%s\n' "$public_ip" >"$root/public-ip"
    fi

    cat >"$root/pg_hba.conf" <<'EOF'
local    all        postgres                          peer
hostssl  clients    autoservice   0.0.0.0/0           scram-sha-256
EOF
    cat >"$root/rabbitmq.conf" <<'EOF'
listeners.tcp = none
listeners.ssl.default = 5671
ssl_options.certfile = /tls/server.pem
ssl_options.keyfile = /tls/server.key
ssl_options.verify = verify_none
ssl_options.fail_if_no_peer_cert = false
EOF
    chmod 0644 "$root/pg_hba.conf" "$root/rabbitmq.conf"
    certbot certonly --standalone --preferred-profile shortlived \
        --ip-address "$public_ip" --cert-name autoservice-pr9 \
        --non-interactive --agree-tos --email "$email" --keep-until-expiring
    copy_certificate
    init_uid=$(docker run --rm --network none --entrypoint id "$postgres_image" -u postgres)
    chown "$init_uid" "$root/postgres-init.sql"
    chmod 0400 "$root/postgres-init.sql"

    if is_ours "$postgres_name"; then
        docker restart "$postgres_name" >/dev/null
    else
        docker run --detach --name "$postgres_name" --label "$label=yes" --restart unless-stopped \
            --memory 768m --publish "0.0.0.0:$pg_port:5432" --env-file "$root/postgres.env" \
            --mount "type=volume,src=autoservice-pr9-pgdata,dst=/var/lib/postgresql/data" \
            --mount "type=bind,src=$root/pg-tls,dst=/tls,readonly" \
            --mount "type=bind,src=$root/pg_hba.conf,dst=/etc/autoservice-pg_hba.conf,readonly" \
            --mount "type=bind,src=$root/postgres-init.sql,dst=/docker-entrypoint-initdb.d/10-autoservice.sql,readonly" \
            "$postgres_image" -c ssl=on -c ssl_cert_file=/tls/server.pem -c ssl_key_file=/tls/server.key \
            -c hba_file=/etc/autoservice-pg_hba.conf -c password_encryption=scram-sha-256 >/dev/null
    fi
    if is_ours "$rabbit_name"; then
        docker restart "$rabbit_name" >/dev/null
    else
        docker run --detach --name "$rabbit_name" --hostname autoservice-pr9-rabbitmq \
            --label "$label=yes" --restart unless-stopped --memory 1g \
            --publish "0.0.0.0:$amqp_port:5671" --env-file "$root/rabbitmq.env" \
            --mount "type=volume,src=autoservice-pr9-rabbitdata,dst=/var/lib/rabbitmq" \
            --mount "type=bind,src=$root/rabbit-tls,dst=/tls,readonly" \
            --mount "type=bind,src=$root/rabbitmq.conf,dst=/etc/rabbitmq/rabbitmq.conf,readonly" \
            "$rabbit_image" >/dev/null
    fi
    wait_for_services
    docker exec "$rabbit_name" rabbitmqctl set_user_tags autoservice >/dev/null
    local self
    self=$(readlink -f "$0")
    if [[ "$self" != "$root/manage.sh" ]]; then
        install -m 0700 "$self" "$root/manage.sh"
    fi
    install_timer
    echo 'VPS: PostgreSQL and RabbitMQ started and passed TLS checks.'
    echo "Credentials are stored in $root. Use 'manage.sh github' to upload the connection strings."
}

renew_certificate() {
    config_exists
    is_ours "$postgres_name" && is_ours "$rabbit_name" || die 'The Autoservice containers were not found.'
    certbot renew --quiet
    if ! cmp -s "$root/acme/live/autoservice-pr9/fullchain.pem" "$root/pg-tls/server.pem"; then
        copy_certificate
        docker restart "$postgres_name" "$rabbit_name" >/dev/null
        wait_for_services
    fi
}

upload_github_secrets() {
    config_exists
    is_ours "$postgres_name" && is_ours "$rabbit_name" || die 'Run install first.'
    command -v gh >/dev/null || die 'GitHub CLI gh is required for this command.'
    if ! gh auth status --hostname github.com >/dev/null 2>&1; then
        gh auth login --hostname github.com --web --git-protocol https
    fi
    [[ "$(gh api user --jq .login)" == lehapivo ]] || die 'Sign in to GitHub as lehapivo.'
    gh secret set ENV_POSTGRES_URL -R lehapivo/f <"$root/postgres-url"
    gh secret set ENV_AMQP_URL -R lehapivo/f <"$root/amqp-url"
    echo 'Saved ENV_POSTGRES_URL and ENV_AMQP_URL in GitHub Actions secrets.'
}

case ${1:-} in
    install) [[ $# == 3 ]] || die 'Usage: bash vps.sh install PUBLIC_IPV4 EMAIL'; install_services "$2" "$3";;
    renew) renew_certificate;;
    github) upload_github_secrets;;
    *) die 'Usage: bash vps.sh install PUBLIC_IPV4 EMAIL | renew | github';;
esac
