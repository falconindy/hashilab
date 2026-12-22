# Single source of truth for values shared across modules. Terraform locals and
# variables do NOT cross module boundaries, so each module still declares its own
# input (that's module encapsulation) — but the *value* lives here once and is
# passed in explicitly below, instead of repeating the literal in every block.
#
# Note these are cluster *data* (baked into issued-cert URLs and OIDC redirect
# URIs), not provider connection config — the vault provider still reads
# VAULT_ADDR from the environment (see providers.tf).
locals {
  vault_address      = "https://vault.i.falconindy.com:8200"
  oidc_discovery_url = "https://id.falconindy.com"

  # Consul HTTP API as host:port (no scheme) — the Vault Consul secrets engine
  # wants address + scheme split (see module.vault_consul). Every Vault server runs a Consul
  # agent whose certificate carries 127.0.0.1, so Vault asks its own node's agent, with no DNS.
  consul_address = "127.0.0.1:8501"

  # The base for the AIA/CRL/OCSP URLs baked into issued certs. Nothing fetches
  # them: certs are served full-chain against a trusted root and CRL/OCSP are not
  # relied on, and the PKI mounts are on their way out.
  vault_pki_url_base = local.vault_address
}
