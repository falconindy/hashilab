variable "jwt_validation_pubkeys" {
  description = <<-EOT
    PEM public keys that verify the cluster's service-account tokens (the k3s
    service-account signing key, as published in its JWKS). Vault validates tokens
    offline against these, so logins keep working while the Kubernetes API is down
    and no reviewer credential has to be held in Vault or tofu state. They are public
    keys. Regenerate when the cluster's signing key changes (a rebuild, not a restore
    from a snapshot, which keeps it): kubectl get --raw /openid/v1/jwks, converted
    to PEM.
  EOT
  type        = list(string)
}

variable "issuer" {
  description = "The `iss` claim of the cluster's service-account tokens."
  type        = string
  default     = "https://kubernetes.default.svc.cluster.local"
}

variable "audience" {
  description = <<-EOT
    The audience workloads request when they mint the token they log in with, and
    the one every role here requires. Not the API server's own audience, so a token
    minted for the Kubernetes API cannot be replayed against Vault, nor the reverse.
  EOT
  type        = string
  default     = "vault"
}

variable "roles" {
  description = <<-EOT
    JWT roles keyed by role name, mirroring modules/vault/nomad-wi. Each carries
    token_policies (pass policies.tf resource attributes so the role orders after
    those policies exist) and an optional include_templated_policy: set it true to
    prepend the module's per-namespace KV policy (the default role, k8s-workloads,
    wants this). The default role stays unbound on purpose: it is the catch-all, and
    its templated policy scopes each token to kv/default/<its own namespace>/*.
    Optional bound_claims / bound_claims_type gate WHICH workloads may assume a role:
    without them any service account in the cluster can name it. Pin a privileged
    role to one account, e.g. { sub = "system:serviceaccount:cert-manager:cert-manager" }.
  EOT
  type = map(object({
    token_policies           = list(string)
    include_templated_policy = optional(bool, false)
    # Filenames under this module's policies/ dir whose vault_policy the module
    # creates and attaches (for a policy that is an implementation detail of one role).
    owned_policies    = optional(list(string), [])
    bound_claims      = optional(map(string))
    bound_claims_type = optional(string)
  }))
}
