# Used by the vault-snapshot CronJob on k3s (role k8s-raft-snapshotter) to take the nightly Vault
# raft snapshot. Deliberately narrow: only the one read below, no management tokens for other
# snapshots.
#
# Named `k8s-raft-snapshots` because Vault has one policy per name.
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
