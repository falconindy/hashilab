# The k3s catalog sync (K3S_MIGRATION.md, item 0.12): a single `consul-k8s-control-plane
# sync-catalog` process on k3s that registers opted-in Kubernetes Services in the Consul
# catalog (no mesh, no sidecars), so the homelab dashboard and Consul DNS keep seeing
# services that have moved off Nomad. It writes through the HTTP API, with this token.
#
# It registers everything under one synthetic node, `k8s-sync`, so the node write is
# limited to that name. The service write has to be broad (`""`): a moved service keeps
# the name it had on Nomad, which is the point, so no prefix can narrow it. That means
# the token can register or deregister ANY service name, so it is delivered only to the
# one ServiceAccount that needs it (the k8s-consul-sync role in Vault), and it is
# read-only on nodes elsewhere.
node "k8s-sync" {
  policy = "write"
}

node_prefix "" {
  policy = "read"
}

service_prefix "" {
  policy = "write"
}
