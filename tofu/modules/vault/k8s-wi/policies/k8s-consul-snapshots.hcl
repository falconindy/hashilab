# Used by the consul-snapshot CronJob on k3s (role k8s-consul-snapshotter) to take the
# nightly Consul snapshot (K3S_MIGRATION.md, item 0.9), the k3s successor of the
# `consul` group of the Nomad cluster-config-snapshotter job.
#
# Consul's `snapshot save` needs a MANAGEMENT token, so this policy is, in effect, the
# right to be a Consul administrator for a few minutes at a time. That is why it reads
# ONLY the dedicated `snapshot` role of the Consul secrets engine (five-minute TTL, ten
# at most; see modules/vault/consul), not `mgmt`, and why the role it belongs to is
# pinned to the one ServiceAccount the CronJob runs as.
path "consul/creds/snapshot" {
  capabilities = ["read"]
}
