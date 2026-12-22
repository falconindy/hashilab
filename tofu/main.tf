variable "bootstrap" {
  description = <<-EOT
    Green-field cold start: generate the root, then generate + sign + import the
    intermediate. Leave false for an existing cluster (import the mounts/roles/
    config instead — see README). Applies to the PKI/SSH modules (the OIDC module
    has no key material, so it's always managed).
  EOT
  type        = bool
  default     = false
}

variable "vault_oidc_client_id" {
  description = "Pocket-ID \"Vault\" client ID. Supply in secrets.auto.tfvars (or TF_VAR_vault_oidc_client_id)."
  type        = string
}

variable "vault_oidc_client_secret" {
  description = "Pocket-ID \"Vault\" client secret. Supply in secrets.auto.tfvars (gitignored)."
  type        = string
  sensitive   = true
}

module "vault_pki" {
  source = "./modules/vault/pki"

  # Root has no ACME; its cluster path only backs OCSP.
  cluster_base = local.vault_pki_url_base
  bootstrap    = var.bootstrap
}

module "vault_pki_int_internal" {
  source = "./modules/vault/pki_int_internal"

  # No ACME; cluster path only backs OCSP, like the root.
  cluster_base    = local.vault_pki_url_base
  root_backend    = module.vault_pki.backend
  root_issuer_ref = module.vault_pki.issuer_name
  bootstrap       = var.bootstrap
}

module "vault_ssh" {
  source = "./modules/vault/ssh"

  bootstrap = var.bootstrap
}

module "vault_oidc" {
  source = "./modules/vault/oidc"

  vault_address      = local.vault_address
  oidc_discovery_url = local.oidc_discovery_url
  oidc_client_id     = var.vault_oidc_client_id
  oidc_client_secret = var.vault_oidc_client_secret
}

module "vault_approle" {
  source = "./modules/vault/approle"

  owned_policy_files = ["internal-server-certs.hcl"]
  token_type         = "batch"
  token_ttl_seconds  = 1200 # 20m
  token_bound_cidrs  = ["10.0.100.0/24", "10.0.1.99/32"]
}

# The Kubernetes workload-identity flow INTO Vault: the jwt-k8s auth method + its
# roles. Pods log in (through the Vault
# Secrets Operator) with a service-account token for audience `vault`, validated
# offline against the cluster's public signing key, and get a token scoped to
# kv/default/<their namespace>/*. See K3S_MIGRATION.md, item 0.2.
module "vault_k8s_wi" {
  source = "./modules/vault/k8s-wi"

  # Public keys only (the cluster's service-account verification keys). Regenerate
  # if the signing key ever changes; see the module's variable for how.
  jwt_validation_pubkeys = jsondecode(file("${path.module}/k3s-sa-pubkeys.json"))

  roles = {
    "k8s-workloads" = {
      # The per-namespace KV policy is the module's accessor-templated one.
      include_templated_policy = true
      token_policies           = []
    }

    "k8s-raft-snapshotter" = {
      # The nightly Vault raft snapshot CronJob (k8s/platform/vault-snapshot/vault-snapshot.yaml): the k3s
      # successor of the Nomad cluster-config-snapshotter's vault group. The policy
      # allows only sys/storage/raft/snapshot, and the role is pinned to the one
      # ServiceAccount the CronJob runs as; it reads no KV.
      owned_policies = ["k8s-raft-snapshots.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:vault-snapshot:vault-snapshot"
      }
    }

    "k8s-cloudflare-token" = {
      # The Cloudflare token for cert-manager's DNS-01 challenge
      # (k8s/platform/cert-manager/cloudflare-token.yaml), delivered by the Vault Secrets
      # Operator. The policy allows reading only kv/k8s/cloudflare, and the role is pinned
      # to the one ServiceAccount the operator authenticates as for it.
      owned_policies = ["k8s-cloudflare-token.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:cert-manager:cloudflare-token"
      }
    }
  }
}

output "vault_pki_backend" {
  value = module.vault_pki.backend
}

output "vault_pki_role" {
  value = module.vault_pki.role_name
}

output "vault_pki_int_internal_backend" {
  value = module.vault_pki_int_internal.backend
}

output "vault_pki_int_internal_role" {
  value = module.vault_pki_int_internal.role_name
}

output "vault_ssh_backend" {
  value = module.vault_ssh.backend
}

output "vault_ssh_role" {
  value = module.vault_ssh.role_name
}

output "vault_approle_role_id" {
  description = "The vault-agent AppRole role_id, for cross-checking against `vault read auth/approle/role/vault-agent/role-id` after import."
  value       = module.vault_approle.role_id
}

output "vault_oidc_path" {
  value = module.vault_oidc.path
}

output "vault_oidc_accessor" {
  value = module.vault_oidc.accessor
}
