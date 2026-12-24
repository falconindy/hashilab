terraform {
  required_version = ">= 1.11" # ephemeral resources and write-only attributes

  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = ">= 5.14" # write-only OIDC attributes, ephemeral kv_secret_v2
    }
  }

  # Where the state lives is up to you. Local state is fine for a POC, BUT the
  # state file can contain secrets — treat it as one (the OIDC client secret does not: it is read from OpenBao and written write-only). Use a secure backend and/or OpenTofu state encryption:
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
