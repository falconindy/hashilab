# Used by the vault-snapshot CronJob on k3s (role k8s-raft-snapshotter) to take the
# nightly Vault raft snapshot (K3S_MIGRATION.md, item 0.9). It is the k3s successor of
# the `raft-snapshots` policy the Nomad job uses, and deliberately NARROWER: that one
# also lets the Nomad job mint Consul and Nomad management tokens for the other two
# snapshots, which the Vault snapshot does not need. Only the one read below.
#
# Named apart from the Nomad module's `raft-snapshots` on purpose: Vault has one policy
# per name, and two modules owning the same name overwrite each other on every apply.
# It also keeps this working after the Nomad module is retired.
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
