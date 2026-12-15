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

# Get Kubernetes auth mount accessor for templated policies
K8S_ACCESSOR=$(vault auth list | awk '$1 == "kubernetes/" {print $3}')
if [ -z "$K8S_ACCESSOR" ]; then
    echo "Failed to resolve kubernetes auth mount accessor." >&2
    exit 1
fi

# 1. Namespace-isolated KV policy & role
echo "Configuring ESO Namespace-Isolated Policies..."
vault policy write eso-ns-policy - << HCL
path "secret/data/{{identity.entity.aliases.${K8S_ACCESSOR}.metadata.service_account_namespace}}" {
  capabilities = ["read"]
}
path "secret/data/{{identity.entity.aliases.${K8S_ACCESSOR}.metadata.service_account_namespace}}/*" {
  capabilities = ["read"]
}
path "secret/metadata/{{identity.entity.aliases.${K8S_ACCESSOR}.metadata.service_account_namespace}}" {
  capabilities = ["read", "list"]
}
path "secret/metadata/{{identity.entity.aliases.${K8S_ACCESSOR}.metadata.service_account_namespace}}/*" {
  capabilities = ["read", "list"]
}
HCL

vault write auth/kubernetes/role/eso-ns-role \
    bound_service_account_names=eso-sa \
    bound_service_account_namespaces="*" \
    policies=eso-ns-policy \
    token_type=service \
    ttl=1h >/dev/null

# 2. Separate DB role ONLY for ecommerce dynamic MySQL credentials
vault policy write eso-db-policy - << 'HCL'
path "database/creds/ms-*" {
  capabilities = ["read"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
HCL

vault write auth/kubernetes/role/eso-db-role \
    bound_service_account_names=eso-sa \
    bound_service_account_namespaces=ecommerce \
    policies=eso-db-policy \
    token_type=service \
    token_no_default_policy=true \
    token_ttl=14h \
    token_max_ttl=14h >/dev/null

# 3. Namespace-isolated dynamic PostgreSQL role
vault policy write eso-pg-policy - << HCL
path "database/creds/{{identity.entity.aliases.${K8S_ACCESSOR}.metadata.service_account_namespace}}-pg-role" {
  capabilities = ["read"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
HCL

vault write auth/kubernetes/role/eso-pg-role \
    bound_service_account_names=eso-sa \
    bound_service_account_namespaces=authentik,kargo \
    policies=eso-pg-policy \
    token_type=service \
    token_no_default_policy=true \
    token_ttl=14h \
    token_max_ttl=14h >/dev/null

# Store Cloudflare token under cert-manager namespace path
vault kv put secret/cert-manager/cloudflare api-token="$CLOUDFLARE_TOKEN" >/dev/null
echo "Vault bootstrap complete."