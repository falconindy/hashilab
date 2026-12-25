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

# The Pocket-ID "Vault" client's credentials live in OpenBao itself (kv/pocket-id/vault: oidc_client_id,
# oidc_client_secret), so they are read from there on every run: the same token tofu already runs
# with, no file to generate and no copy to keep. The ephemeral read is never stored in the plan or
# the state, and the auth backend takes it through its write-only attributes. Those cannot be
# compared, so `oidc_client_version` is what makes tofu write them: the provider sends the secret on
# every update only while that number is set, and a change to it is what makes a plan. Nothing
# can read a secret's own version without also putting its values in the state, so after rotating
# the secret in OpenBao (`bao kv patch kv/pocket-id/vault ...`) raise this number by one.
ephemeral "vault_kv_secret_v2" "oidc_client" {
  mount = "kv"
  name  = "pocket-id/vault"
}

locals {
  oidc_client_version = 1
}

module "vault_ssh" {
  source = "./modules/vault/ssh"

  bootstrap = var.bootstrap
}

module "vault_oidc" {
  source = "./modules/vault/oidc"

  vault_address       = local.vault_address
  oidc_discovery_url  = local.oidc_discovery_url
  oidc_client_id      = ephemeral.vault_kv_secret_v2.oidc_client.data["oidc_client_id"]
  oidc_client_secret  = ephemeral.vault_kv_secret_v2.oidc_client.data["oidc_client_secret"]
  oidc_client_version = local.oidc_client_version
}

# The Kubernetes workload-identity flow INTO Vault: the jwt-k8s auth method + its
# roles. Pods log in (through the Vault
# Secrets Operator) with a service-account token for audience `vault`, validated
# offline against the cluster's public signing key, and get a token scoped to
# kv/apps/<their namespace>/*.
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

    "k8s-openbao-snapshotter" = {
      # The nightly OpenBao raft snapshot CronJob (k8s/platform/openbao-snapshot). Same
      # one-read policy (k8s-raft-snapshots), pinned to its own ServiceAccount.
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

    "k8s-postgres-roles" = {
      # The database passwords of the shared PostgreSQL cluster's roles
      # (k8s/apps/postgres/roles.yaml): kv/apps/<app>/db only, for one ServiceAccount.
      owned_policies = ["k8s-postgres-roles.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:postgres:database-roles"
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
