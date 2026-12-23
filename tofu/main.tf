variable "bootstrap" {
  description = <<-EOT
    Green-field cold start: generate the SSH client CA's signing keypair. Leave
    false for an existing cluster (import the mount/role instead — see README).
    Applies to the SSH module (the OIDC module has no key material, so it's
    always managed).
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

# The Kubernetes workload-identity flow INTO Vault: the jwt-k8s auth method + its
# roles. Pods log in (through the Vault
# Secrets Operator) with a service-account token for audience `vault`, validated
# offline against the cluster's public signing key, and get a token scoped to
# kv/default/<their namespace>/*.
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
      # The nightly Vault raft snapshot CronJob (k8s/platform/vault-snapshot/vault-snapshot.yaml).
      # The policy allows only sys/storage/raft/snapshot, and the role is pinned to the one
      # ServiceAccount the CronJob runs as; it reads no KV.
      owned_policies = ["k8s-raft-snapshots.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:vault-snapshot:vault-snapshot"
      }
    }

    "k8s-openbao-snapshotter" = {
      # The nightly OpenBao raft snapshot CronJob (k8s/platform/openbao-snapshot). Same
      # one-read policy as the Vault job's role, pinned to its own ServiceAccount.
      owned_policies = ["k8s-raft-snapshots.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:openbao-snapshot:openbao-snapshot"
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

output "vault_ssh_backend" {
  value = module.vault_ssh.backend
}

output "vault_ssh_role" {
  value = module.vault_ssh.role_name
}

output "vault_oidc_path" {
  value = module.vault_oidc.path
}

output "vault_oidc_accessor" {
  value = module.vault_oidc.accessor
}
