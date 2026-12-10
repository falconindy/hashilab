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

variable "nomad_oidc_client_id" {
  description = "Pocket-ID \"Nomad\" client ID (a DIFFERENT client from Vault's). Supply in secrets.auto.tfvars."
  type        = string
}

variable "nomad_oidc_client_secret" {
  description = "Pocket-ID \"Nomad\" client secret. Supply in secrets.auto.tfvars (gitignored)."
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

module "vault_pki_int" {
  source = "./modules/vault/pki_int"

  # Kept on the https/DNS endpoint from when the cluster path was also the ACME
  # directory (now disabled); it backs OCSP. aia_base defaults to cluster_base,
  # so the *.service.home leaf certs carry https/DNS AIA (current behavior).
  # Set aia_base = local.vault_plaintext_base if you'd rather their AIA/CRL be
  # loop-free http — at the cost of off-node CRL fetches not resolving.
  cluster_base = local.vault_address
  root_backend = module.vault_pki.backend
  # Chain the intermediate's signing issuer to the root the pki module owns.
  root_issuer_ref = module.vault_pki.issuer_name
  bootstrap       = var.bootstrap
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

module "vault_nomad" {
  source = "./modules/vault/nomad"

  nomad_address = local.nomad_address
}

# The Nomad workload-identity flow INTO Vault: the jwt-nomad auth method + its
# roles. The Vault-side twin of module.consul_nomad_wi. NB module.vault_nomad
# above is the OPPOSITE direction (Vault minting Nomad mgmt tokens); this is Nomad
# allocs logging in to Vault. The accessor-templated nomad-workloads policy is
# owned by the module (it must embed the mount accessor), as is raft-snapshots
# (the raft-snapshotter role opts in via owned_policies). Must exist before
# Nomad's vault{} default_identity goes live (see module).
module "vault_nomad_wi" {
  source = "./modules/vault/nomad-wi"

  roles = {
    "nomad-workloads" = {
      # The per-workload KV policy is the module's accessor-templated one.
      include_templated_policy = true
      token_policies           = []
    }
    "raft-snapshotter" = {
      # raft-snapshots is owned by the module (modules/vault/nomad-wi/policies) —
      # only this role uses it.
      token_policies = []
      owned_policies = ["raft-snapshots.hcl"]
      # This role hands out Consul + Nomad management tokens, so pin it to the one
      # job that's meant to use it. Nomad's workload-identity nomad_job_id claim is
      # the PARENT job id even for a periodic child — the timestamped child id shows
      # up in the alloc's Job ID and in `sub`, but NOT in this claim — so match the
      # bare parent name (exact, no glob needed).
      bound_claims = {
        nomad_job_id = "cluster-config-snapshotter"
      }
    }
    "traefik" = {
      # traefik-certs (modules/vault/nomad-wi/policies) lets it issue from
      # pki_int/issue/traefik. Pinned to the internal traefik job; it reads no KV,
      # so no templated policy.
      token_policies = []
      owned_policies = ["traefik-certs.hcl"]
      bound_claims = {
        nomad_job_id = "traefik"
      }
    }
    "docker-registry" = {
      # registry-certs lets it issue from pki_int/issue/registry (exact registry
      # hostnames only). Pinned to the docker-registry job; reads no KV.
      token_policies = []
      owned_policies = ["registry-certs.hcl"]
      bound_claims = {
        nomad_job_id = "docker-registry"
      }
    }
    "hub-bridge" = {
      # hub-bridge-certs lets it issue from pki_int/issue/hub-bridge (its one
      # hostname). Pinned to the hub-bridge job; reads no KV.
      token_policies = []
      owned_policies = ["hub-bridge-certs.hcl"]
      bound_claims = {
        nomad_job_id = "hub-bridge"
      }
    }
  }
}

# The Kubernetes workload-identity flow INTO Vault: the jwt-k8s auth method + its
# roles, the k3s twin of module.vault_nomad_wi. Pods log in (through the Vault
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

    "k8s-traefik-certs" = {
      # Lets the k3s internal Traefik issue its *.service.home wildcard from
      # pki_int/issue/traefik (module-owned k8s-traefik-certs policy; the name is
      # prefixed because the Nomad module owns a `traefik-certs` and Vault has one
      # policy per name). Pinned to the one ServiceAccount the VaultPKISecret
      # authenticates as; it reads no KV.
      owned_policies = ["k8s-traefik-certs.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:traefik:traefik-certs"
      }
    }

    "k8s-consul-sync" = {
      # The k3s Consul catalog sync (k8s/platform/consul-sync/consul-sync.yaml) fetches its Consul ACL token
      # through the Vault Secrets Operator. The policy allows reading that one KV path;
      # the role is pinned to the one ServiceAccount the sync runs as.
      owned_policies = ["k8s-consul-sync.hcl"]
      token_policies = []
      bound_claims = {
        sub = "system:serviceaccount:consul-sync:consul-sync"
      }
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

module "nomad_oidc" {
  source = "./modules/nomad/oidc"

  nomad_address      = local.nomad_address
  oidc_discovery_url = local.oidc_discovery_url
  oidc_client_id     = var.nomad_oidc_client_id
  oidc_client_secret = var.nomad_oidc_client_secret
}

# The Vault Consul secrets engine — mints break-glass Consul management tokens
# (bin/supercow). Mirrors module.vault_nomad; needs a Consul management token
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

# The Nomad workload-identity flow into Consul: the nomad-workloads JWT auth
# method, the per-service + serviceless binding rules, and the nomad-tasks role.
# Apply this BEFORE Nomad's consul{} gets its identity blocks (see the module).
module "consul_nomad_wi" {
  source = "./modules/consul/nomad-wi"

  nomad_jwks_url = local.nomad_jwks_url
  # nomad-tasks and the task-identity policies below are owned by the module
  # (modules/consul/nomad-wi/policies) — it's their only consumer.

  # Task identities that need more than the read-only nomad-tasks role. The two
  # Traefik ingresses run connectaware and fetch their own Connect leaf cert
  # (service:write on their service); Prometheus scrapes Consul's agent metrics
  # (agent:read). Prometheus's task shares job "monitoring" and task name
  # "server" with blackbox-exporter, but only the prometheus task carries a
  # consul{} block, so it's the only one that ever mints this token.
  task_identity_roles = {
    traefik = {
      policy_file = "traefik.hcl"
      selector    = "value.nomad_job_id == \"traefik\" and \"nomad_service\" not in value"
    }
    traefik-ingress = {
      policy_file = "traefik-ingress.hcl"
      selector    = "value.nomad_job_id == \"traefik-ingress\" and \"nomad_service\" not in value"
    }
    prometheus = {
      policy_file = "prometheus.hcl"
      selector    = "value.nomad_job_id == \"monitoring\" and value.nomad_task == \"server\" and \"nomad_service\" not in value"
    }
    # CoreDNS reads the per-name DNS flip list (dns/flip/*) from Consul KV when it
    # renders its Corefile; see policies/coredns.hcl.
    coredns = {
      policy_file = "coredns.hcl"
      selector    = "value.nomad_job_id == \"coredns\" and \"nomad_service\" not in value"
    }
  }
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

output "vault_pki_int_backend" {
  value = module.vault_pki_int.backend
}

output "vault_pki_int_role" {
  value = module.vault_pki_int.role_name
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

output "vault_nomad_backend" {
  value = module.vault_nomad.backend
}

output "vault_nomad_role" {
  value = module.vault_nomad.role_name
}

output "vault_nomad_wi_auth_method_path" {
  value = module.vault_nomad_wi.auth_method_path
}

output "vault_nomad_wi_roles" {
  value = module.vault_nomad_wi.role_names
}

output "nomad_oidc_auth_method" {
  value = module.nomad_oidc.auth_method_name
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

output "consul_nomad_wi_auth_method" {
  value = module.consul_nomad_wi.auth_method_name
}
