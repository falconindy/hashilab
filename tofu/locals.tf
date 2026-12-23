# Single source of truth for values shared across modules. Terraform locals and
# variables do NOT cross module boundaries, so each module still declares its own
# input (that's module encapsulation) — but the *value* lives here once and is
# passed in explicitly below, instead of repeating the literal in every block.
#
# Note these are cluster *data* (the Vault address the roles and OIDC config point at), not provider connection config — the vault provider still reads
# VAULT_ADDR from the environment (see providers.tf).
locals {
  # The address clients reach the server on (OpenBao's API port), which the OIDC role lists as its
  # UI callback.
  vault_address      = "https://vault.i.falconindy.com:8200"
  oidc_discovery_url = "https://id.falconindy.com"
}
