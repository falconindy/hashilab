# Used by the openbao-snapshot CronJob on k3s (role k8s-openbao-snapshotter) to take the nightly OpenBao
# raft snapshot. Deliberately narrow: only the one read below, no management tokens for other
# snapshots.
#
# Named `k8s-raft-snapshots` because Vault has one policy per name.
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
