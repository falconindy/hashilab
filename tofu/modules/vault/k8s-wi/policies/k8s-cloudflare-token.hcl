# Used by the Vault Secrets Operator on behalf of cert-manager (role
# k8s-cloudflare-token) to deliver the Cloudflare API token that cert-manager uses for
# the ACME DNS-01 challenge of the *.i.falconindy.com wildcard (K3S_MIGRATION.md,
# section 11.3). It reads that ONE KV path and nothing else.
#
# The token itself is the sensitive part: Cloudflare scopes tokens by zone, so it can edit
# every DNS record in falconindy.com. It is therefore held in exactly one place, here in
# Vault, and reaches the cluster only as a Secret in the cert-manager namespace.
path "kv/data/k8s/cloudflare" {
  capabilities = ["read"]
}
