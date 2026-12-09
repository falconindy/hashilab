# Used by the cluster-config-snapshotter job (role raft-snapshotter). Consul and
# Nomad snapshot save both require a management token, so mint short-lived ones from
# the Consul/Nomad secrets engines. (Vault's own raft snapshot no longer runs here:
# it is a CronJob on k3s with its own narrower role, k8s-raft-snapshotter.)
path "consul/creds/mgmt" {
  capabilities = ["read"]
}

path "nomad/creds/mgmt" {
  capabilities = ["read"]
}
