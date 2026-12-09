#!/bin/sh
set -eu

CLOUDFLARE_TOKEN="${CLOUDFLARE_TOKEN:-${1:-}}"
if [ -z "$CLOUDFLARE_TOKEN" ]; then
    echo "Usage: $0 <cloudflare_api_token>" >&2
    exit 1
fi

umask 077

get_root_token() {
    awk -F'"' '/"root_token":/ {print $4; exit}' "$1"
}

get_unseal_keys() {
    awk '/"unseal_keys_b64":/{flag=1; next} /\]/{flag=0} flag {gsub(/[",[:space:]]/, ""); if (length($0) > 0) print}' "$1" | head -n 3
}

# Check if Vault is already initialized
if vault status 2>&1 | grep -q "Initialized.*true"; then
    echo "Vault is already initialized."
    if [ -n "${VAULT_TOKEN:-}" ]; then
        echo "Using provided VAULT_TOKEN to reconcile configuration..."
    elif [ -f /tmp/cluster-keys.json ]; then
        VAULT_TOKEN=$(get_root_token /tmp/cluster-keys.json)
        export VAULT_TOKEN
    else
        echo "No VAULT_TOKEN or /tmp/cluster-keys.json found. Skipping bootstrap."
        exit 0
    fi
else
    echo "Initializing Vault..."
    vault operator init -key-shares=5 -key-threshold=3 -format=json > /tmp/cluster-keys.json

    for key in $(get_unseal_keys /tmp/cluster-keys.json); do
        vault operator unseal "$key" >/dev/null
    done

    VAULT_TOKEN=$(get_root_token /tmp/cluster-keys.json)
    export VAULT_TOKEN
fi

# Enable KV v2 & Kubernetes auth
vault secrets list | grep -q "^secret/" || vault secrets enable -path=secret kv-v2
vault auth list | grep -q "^kubernetes/" || vault auth enable kubernetes
vault write auth/kubernetes/config \
    kubernetes_host="https://kubernetes.default.svc:443" >/dev/null

# Configure ESO policy and role
echo "Configuring ESO Policies..."
vault policy write eso-policy - << 'HCL'
path "secret/data/*" {
  capabilities = ["read"]
}
path "secret/metadata/*" {
  capabilities = ["read", "list"]
}
path "database/creds/*" {
  capabilities = ["read"]
}
HCL

vault write auth/kubernetes/role/eso-role \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=eso-policy \
    token_type=batch \
    ttl=24h >/dev/null

vault kv put secret/cloudflare api-token="$CLOUDFLARE_TOKEN" >/dev/null
echo "Vault bootstrap complete."