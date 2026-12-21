# ── The JWT auth method ──────────────────────────────────────────────────────
# The Kubernetes twin of modules/vault/nomad-wi. Pods that need a Vault secret mint
# a short-lived service-account token for audience `vault` (the Vault Secrets
# Operator does this) and log in here to get a Vault token scoped to their own
# namespace.
#
# ── Why a JWT method with static public keys, not the `kubernetes` method. The
# kubernetes method calls the API's TokenReview on every login, which needs a
# reviewer token held by Vault (a long-lived credential in tofu state) and makes
# Vault depend on the API server being up. Here Vault verifies the token's RS256
# signature against the cluster's public signing key, offline: no reviewer
# credential, and logins survive an API outage. The cost is that the key must be
# updated here if the cluster's signing key ever changes (see the variable).
# The API's JWKS endpoint cannot be used instead, because it requires credentials.
#
# ── Ordering: this must exist before the first pod tries to log in, like the Nomad
# method must exist before a job with a vault{} block deploys.
resource "vault_jwt_auth_backend" "k8s_workloads" {
  path = "jwt-k8s"
  type = "jwt"
  # trimspace: Vault stores each key without its trailing newline, and PEM text
  # normally ends in one. Passing it through untrimmed makes every plan show an
  # in-place change that is invisible in the rendered diff (it only differs by the
  # newline), which is permanent noise and defeats drift detection.
  jwt_validation_pubkeys = [for k in var.jwt_validation_pubkeys : trimspace(k)]
  bound_issuer           = var.issuer
  default_role           = "k8s-workloads"
  # k3s signs service-account tokens with RS256, so accept only that.
  jwt_supported_algs = ["RS256"]
}

# ── The templated per-namespace policy ───────────────────────────────────────
# Scopes every default workload to its own KV subtree via Vault ACL templating,
# keyed on the pod's NAMESPACE (the Kubernetes isolation boundary, which needs
# cluster-level rights to create) and not on a service-account name. The first
# path segment is fixed at "default" on purpose: it is the Nomad namespace every
# existing secret lives under (kv/default/<job>), so a namespace named after the job
# reads the same path the job does today, and no secret has to move. The policy body
# must embed THIS mount's accessor, so it is rendered here (as in nomad-wi) rather
# than kept as a static file. chomp() matches how Vault stores policies.
resource "vault_policy" "k8s_workloads" {
  name = "k8s-workloads"
  policy = chomp(templatefile("${path.module}/templates/k8s-workloads.hcl.tftpl", {
    accessor = vault_jwt_auth_backend.k8s_workloads.accessor
  }))
}

# ── Policies owned by this module ────────────────────────────────────────────
# Colocated in policies/ because each is an implementation detail of one role
# defined here and nothing outside references it (e.g. k8s-raft-snapshots, used only
# by the k8s-raft-snapshotter role). A role opts in by filename via roles[*].owned_policies.
# Vault has ONE policy per name across all modules, so a file here must not share a
# name with one in modules/vault/nomad-wi/policies (two resources with the same
# policy name overwrite each other on every apply, a permanent flip-flop in plan).
# Hence the k8s- prefix.
# Same file-per-policy convention as modules/vault/nomad-wi; chomp() to match Vault
# stripping trailing whitespace.
resource "vault_policy" "owned" {
  for_each = fileset("${path.module}/policies", "*.hcl")

  name   = trimsuffix(each.value, ".hcl")
  policy = chomp(file("${path.module}/policies/${each.value}"))
}

# ── The roles ────────────────────────────────────────────────────────────────
# One role per distinct policy set. A VaultAuth with no explicit role resolves to
# default_role (k8s-workloads); a workload that needs more names its role.
#
# Tokens are PERIODIC (token_period set, token_ttl/token_max_ttl left 0), exactly
# like the Nomad roles: the operator renews them for as long as the workload runs.
resource "vault_jwt_auth_backend_role" "this" {
  for_each = var.roles

  backend   = vault_jwt_auth_backend.k8s_workloads.path
  role_name = each.key
  role_type = "jwt"

  bound_audiences = [var.audience]

  # Optional per-role claim gate; null on unbound roles (the default catch-all).
  bound_claims      = each.value.bound_claims
  bound_claims_type = each.value.bound_claims_type

  # `sub` is system:serviceaccount:<namespace>:<name>, unique per account, so it
  # names the Vault entity alias.
  user_claim = "sub"

  # Copied onto entity-alias metadata so the templated policy can interpolate them.
  # The leading "/" makes the key a JSON pointer, which is how the nested
  # `kubernetes.io` claim is reached (the plugin treats any key starting with "/"
  # that way).
  claim_mappings = {
    "/kubernetes.io/namespace"           = "service_account_namespace"
    "/kubernetes.io/serviceaccount/name" = "service_account_name"
  }

  token_type = "service"
  token_policies = concat(
    each.value.include_templated_policy ? [vault_policy.k8s_workloads.name] : [],
    [for f in each.value.owned_policies : vault_policy.owned[f].name],
    each.value.token_policies,
  )
  token_period = 1800 # 30m
}
