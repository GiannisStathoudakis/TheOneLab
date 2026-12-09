#!/bin/sh
set -eu

if [ -z "${CLOUDFLARE_TOKEN:-}" ]; then
    echo "Error: CLOUDFLARE_TOKEN environment variable is required." >&2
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

# ------------------------------------------------------------------
# Scoped ESO Policies & Roles (Least Privilege)
# ------------------------------------------------------------------
echo "Configuring Scoped ESO Policies..."

# 1. cert-manager: ONLY Cloudflare DNS-01 token
vault policy write eso-cert-manager-policy - << 'HCL'
path "secret/data/cloudflare" {
  capabilities = ["read"]
}
path "secret/metadata/cloudflare" {
  capabilities = ["read"]
}
HCL

vault write auth/kubernetes/role/eso-cert-manager-role \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=eso-cert-manager-policy \
    ttl=1h >/dev/null

# 2. ecommerce: ONLY dynamic DB credentials for microservices
vault policy write eso-ecommerce-policy - << 'HCL'
path "database/creds/ms-*" {
  capabilities = ["read"]
}
HCL

vault write auth/kubernetes/role/eso-ecommerce-role \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=eso-ecommerce-policy \
    ttl=1h >/dev/null

# 3. platform/infra: KV secrets EXCEPT cloudflare
vault policy write eso-platform-policy - << 'HCL'
path "secret/data/*" {
  capabilities = ["read"]
}
path "secret/metadata/*" {
  capabilities = ["read", "list"]
}
path "secret/data/cloudflare" {
  capabilities = ["deny"]
}
path "secret/metadata/cloudflare" {
  capabilities = ["deny"]
}
HCL

vault write auth/kubernetes/role/eso-platform-role \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=eso-platform-policy \
    ttl=1h >/dev/null

# 4. kargo (inside ecommerce namespace): ONLY Kargo Git token
vault policy write eso-kargo-policy - << 'HCL'
path "secret/data/Kargo" {
  capabilities = ["read"]
}
path "secret/metadata/Kargo" {
  capabilities = ["read"]
}
path "secret/data/secret/Kargo" {
  capabilities = ["read"]
}
path "secret/metadata/secret/Kargo" {
  capabilities = ["read"]
}
HCL

vault write auth/kubernetes/role/eso-kargo-role \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=eso-kargo-policy \
    ttl=1h >/dev/null

# Write Cloudflare token via stdin so it never appears in process argv
printf '{"api-token":"%s"}\n' "$CLOUDFLARE_TOKEN" | vault kv put secret/cloudflare - >/dev/null
echo "Vault bootstrap complete."