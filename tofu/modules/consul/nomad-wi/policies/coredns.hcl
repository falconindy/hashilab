# Bound (via the `coredns` Consul role + a job-scoped nomad-workloads binding rule,
# module.consul_nomad_wi) to CoreDNS's TASK workload identity. The Corefile template
# reads the per-name DNS flip list from Consul KV (K3S_MIGRATION.md, item 0.4):
# every key under dns/flip/ names a hostname (e.g. dns/flip/d for d.service.home)
# that is answered with the k3s ingress address instead of the Nomad Traefik's.
#
# READ only, on that one prefix. Flipping is done by an operator with the
# management token (bin/supercow): `consul kv put dns/flip/<name> ...` and rolled
# back with `consul kv delete dns/flip/<name>`. Catalog read for the rest of the
# template comes from the nomad-tasks role the same token also carries, so it is
# deliberately not repeated here.
key_prefix "dns/flip/" {
  policy = "read"
}
