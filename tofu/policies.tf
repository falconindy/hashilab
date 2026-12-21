# ── ACL policies ─────────────────────────────────────────────────────────────
# One resource per policy file — policies/vault/*.hcl are the source of truth for
# the cross-cutting/human-facing policies. Keyed on filename; add or remove a file to add or remove the
# policy, and the policy name is the filename minus the extension. (A policy
# that's an implementation detail of one module lives in that module's own
# policies/ dir and is owned there instead — see the modules.)
#
# There's deliberately no Consul equivalent: Consul's admin is the built-in
# `global-management`, delivered to humans as an ephemeral token via the Vault
# Consul secrets engine + bin/supercow, so there are no root-level Consul policy
# files to reconcile. Every Consul policy is module-owned (modules/consul/*).
#
# tofu only manages — and only deletes — the policies backed by a file here.
# Built-ins (Vault `default`/`root`, Consul `global-management`) aren't file-backed, so tofu
# never touches them. A policy created out of band is likewise left alone.
#
# Vault strips trailing whitespace from stored policies, so chomp() the file to match (else a
# phantom trailing-newline diff every plan).

resource "vault_policy" "this" {
  for_each = fileset("${path.module}/policies/vault", "*.hcl")

  name   = trimsuffix(each.value, ".hcl")
  policy = chomp(file("${path.module}/policies/vault/${each.value}"))
}
