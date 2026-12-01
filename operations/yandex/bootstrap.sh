#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: bash bootstrap.sh FOLDER_ID [NETWORK_ID]" >&2
    exit 2
fi

folder_id=$1
network_id=${2:-}
repo=lehapivo/f
registry_name=autoservice-pr9
container_name=sedov-autoservice-clients
work=$(mktemp -d)
pending_key=

cleanup() {
    if [[ -n "$pending_key" ]]; then
        if ! yc iam key delete "$pending_key" >/dev/null; then
            echo "Delete the unused Yandex Cloud key $pending_key in IAM." >&2
        fi
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT

command -v yc >/dev/null
command -v jq >/dev/null
if ! command -v gh >/dev/null; then
    echo "Install GitHub CLI using https://cli.github.com/ or use a shell where gh is installed." >&2
    exit 2
fi

if ! gh auth status --hostname github.com >/dev/null 2>&1; then
    gh auth login --hostname github.com --web --git-protocol https --skip-ssh-key
fi
if [[ "$(gh api user --jq .login)" != lehapivo ]]; then
    echo "Select the lehapivo account in GitHub CLI before continuing." >&2
    exit 2
fi
gh secret list -R "$repo" >/dev/null
yc resource-manager folder get "$folder_id" --format json >/dev/null

ask_url() {
    printf '%s (Enter to leave it for later): ' "$1" >&2
    IFS= read -rs value </dev/tty
    printf '\n' >&2
    printf '%s' "$value"
}
postgres_url=$(ask_url "Cloud PostgreSQL URL")
amqp_url=$(ask_url "Cloud RabbitMQ URL")

if [[ -n "$network_id" ]]; then
    yc vpc network get "$network_id" --format json >/dev/null
fi

account_id() {
    local name=$1 id
    id=$(yc iam service-account list --folder-id "$folder_id" --format json \
        | jq -r --arg name "$name" '.[] | select(.name == $name) | .id')
    if [[ -z "$id" ]]; then
        id=$(yc iam service-account create --folder-id "$folder_id" --name "$name" --format json \
            | jq -er .id)
    fi
    printf '%s' "$id"
}
deploy_sa=$(account_id autoservice-pr9-deploy)
runtime_sa=$(account_id autoservice-pr9-runtime)

registry_id=$(yc container registry list --folder-id "$folder_id" --format json \
    | jq -r --arg name "$registry_name" '.[] | select(.name == $name) | .id')
if [[ -z "$registry_id" ]]; then
    registry_id=$(yc container registry create --folder-id "$folder_id" --name "$registry_name" --format json \
        | jq -er .id)
fi

yc container registry add-access-binding "$registry_id" \
    --role container-registry.images.pusher --service-account-id "$deploy_sa" >/dev/null
yc container registry add-access-binding "$registry_id" \
    --role container-registry.images.puller --service-account-id "$runtime_sa" >/dev/null
yc resource-manager folder add-access-binding "$folder_id" \
    --role serverless-containers.editor --service-account-id "$deploy_sa" >/dev/null
yc resource-manager folder add-access-binding "$folder_id" \
    --role serverless-containers.containerInvoker --service-account-id "$deploy_sa" >/dev/null
if [[ -n "$network_id" ]]; then
    yc resource-manager folder add-access-binding "$folder_id" \
        --role vpc.user --service-account-id "$deploy_sa" >/dev/null
fi
yc iam service-account add-access-binding "$runtime_sa" \
    --role iam.serviceAccounts.user --subject "serviceAccount:$deploy_sa" >/dev/null

set_secret() {
    printf '%s' "$2" | gh secret set "$1" -R "$repo"
}

yc iam key create --service-account-id "$deploy_sa" --output "$work/authorized-key.json" >/dev/null
pending_key=$(jq -er .id "$work/authorized-key.json")
gh secret set YC_KEYS -R "$repo" <"$work/authorized-key.json"
pending_key=
set_secret YC_REGISTRY_ID "$registry_id"
set_secret YC_FOLDER_ID "$folder_id"
set_secret YC_CONTAINER_NAME "$container_name"
set_secret YC_SA_ID "$runtime_sa"
if [[ -n "$postgres_url" ]]; then
    set_secret ENV_POSTGRES_URL "$postgres_url"
fi
if [[ -n "$amqp_url" ]]; then
    set_secret ENV_AMQP_URL "$amqp_url"
fi
if [[ -n "$network_id" ]]; then
    gh variable set YC_NETWORK_ID -R "$repo" --body "$network_id"
fi
echo 'Saved Yandex Cloud settings to lehapivo/f.'
echo 'After both connection URLs are set, enable AUTOSERVICE_DEPLOY_YC=true and notify Codex to start the deployment.'
