# Used by the k3s catalog sync (role k8s-consul-sync, via the Vault Secrets Operator) to
# fetch its Consul ACL token (K3S_MIGRATION.md, item 0.12). One path, read only: the
# token that tofu mints in modules/consul/acl and stashes at kv/consul/tokens/*.
#
# The templated per-namespace policy cannot be used here: the token lives under
# consul/tokens, not under default/<namespace>, because the Ansible roles read it from
# there. A dedicated role keeps the grant to exactly this one secret.
path "kv/data/consul/tokens/consul-sync-catalog" {
  capabilities = ["read"]
}
