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

  # Root has no ACME; its cluster path only backs OCSP. Keep it on the plaintext,
  # node-local endpoint (AIA/CRL/OCSP over http, loop-free).
  cluster_base = local.vault_plaintext_base
  bootstrap    = var.bootstrap
}

module "vault_pki_int_internal" {
  source = "./modules/vault/pki_int_internal"

  # No ACME; cluster path only backs OCSP. Plaintext node-local, like the root.
  cluster_base    = local.vault_plaintext_base
  root_backend    = module.vault_pki.backend
  root_issuer_ref = module.vault_pki.issuer_name
  bootstrap       = var.bootstrap
}

# The Vault side of Consul Connect's mesh CA: the pki_int_connect intermediate
# mount, the least-privilege provider policy, and a keyless AppRole role the
# Consul servers log in with (role_id stashed in Vault KV for the consul role).
# Consul itself generates + rotates the intermediate and all leaf certs; the
# root (module.vault_pki) only signs the intermediate. The Consul-side provider
# switch is applied out of band with `consul connect ca set-config` — see
# README / RUNBOOK.
module "vault_pki_int_connect" {
  source = "./modules/vault/pki_int_connect"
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

    "k8s-consul-snapshotter" = {
      # The nightly Consul snapshot CronJob (k8s/platform/consul-snapshot/consul-snapshot.yaml):
      # the k3s successor of the Nomad cluster-config-snapshotter's consul group, so
      # Consul's backup does not depend on Nomad. Consul snapshots need a management
      # token; the policy allows reading only the short-lived `snapshot` role, and the
      # role is pinned to the one ServiceAccount the CronJob runs as.
      owned_policies = ["k8s-consul-snapshots.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:consul-snapshot:consul-snapshot"
      }
    }
  }
}

# The Vault Consul secrets engine — mints break-glass Consul management tokens
# (bin/supercow). Needs a Consul management token
# in CONSUL_HTTP_TOKEN (see providers.tf).
module "vault_consul" {
  source = "./modules/vault/consul"

  consul_address = local.consul_address
}

# The baseline Consul ACL layer: the anonymous-token attachment and the
# non-expiring daemon tokens (also stashed in Vault KV for the Ansible roles).
# The module owns these baseline policies (modules/consul/acl/policies) since it's
# their only consumer; the daemon-token set and anonymous policy are its defaults.
module "consul_acl" {
  source = "./modules/consul/acl"
}

# The mesh config-entry layer: the Consul config entries that shape the Connect
# mesh (service intentions for L4 authz, global proxy defaults, and so on — see
# the module). Needs the same Consul management token in CONSUL_HTTP_TOKEN as the
# other Consul modules (see providers.tf).
module "consul_mesh" {
  source = "./modules/consul/mesh"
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

output "vault_pki_int_connect_backend" {
  value = module.vault_pki_int_connect.backend
}

output "consul_connect_ca_role_id" {
  description = "role_id for Consul servers' connect.ca_config auth_method. Also in Vault KV (kv/consul/connect-ca), which the consul role reads."
  value       = module.vault_pki_int_connect.role_id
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

output "vault_consul_backend" {
  value = module.vault_consul.backend
}

output "vault_consul_role" {
  value = module.vault_consul.role_name
}

output "consul_daemon_token_accessors" {
  description = "Map of daemon token name -> accessor (safe to expose; the secrets are in Vault KV / state)."
  value       = module.consul_acl.daemon_token_accessors
}

