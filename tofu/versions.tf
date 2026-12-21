terraform {
  required_version = ">= 1.7"

  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = ">= 5.7"
    }
    # Used only by modules/vault/nomad, to own the dedicated Nomad management
    # token the secrets engine is configured with.
    nomad = {
      source  = "hashicorp/nomad"
      version = ">= 2.4"
    }
    # Drives the Consul ACL layer: policies, the anonymous-token attachment, the
    # daemon tokens, and the nomad-workloads auth method + binding rules. Also
    # owns the dedicated management token the Vault Consul secrets engine uses.
    consul = {
      source  = "hashicorp/consul"
      version = ">= 2.20"
    }
  }

  # Where the state lives is up to you. Local state is fine for a POC, BUT the
  # state file contains secrets — treat it as one. The Consul *management* token
  # the Consul secrets engine uses (module.vault_consul), and the non-expiring
  # Consul daemon tokens (module.consul_acl, also mirrored into Vault KV) all
  # land in state. The Nomad management token's secret_id is fetched ephemerally
  # and never persisted. Use a secure backend and/or OpenTofu state encryption:
  #
  #   encryption {
  #     key_provider "pbkdf2" "k" { passphrase = "..." }   # or a KMS/Vault provider
  #     method "aes_gcm" "m" { keys = key_provider.pbkdf2.k }
  #     state  { method = method.aes_gcm.m }
  #     plan   { method = method.aes_gcm.m }
  #   }
  #
  # State lives in a Postgres on the bastion (roles/tofu_state), which listens on a
  # unix socket only. Run tofu through `bin/tofu-state`, which opens an SSH tunnel
  # to that socket on 127.0.0.1:15432 (keep the port in step with the wrapper) and
  # closes it afterwards. There is no database password: the server maps your SSH
  # login to the `tofu` role, so the credential is your SSH cert (or the
  # break-glass key) and the tunnel is the encryption. The state is NOT encrypted
  # at rest (see the encryption block above if you change your mind) and holds
  # secret_ids, so the database and its nightly dump to the NAS
  # (tofu-state-backup) are the only copies there should be.
  backend "pg" {
    conn_str = "postgres://tofu@127.0.0.1:15432/tofu_state?sslmode=disable"
  }
}
