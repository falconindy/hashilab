# Single source of truth for values shared across modules. Terraform locals and
# variables do NOT cross module boundaries, so each module still declares its own
# input (that's module encapsulation) — but the *value* lives here once and is
# passed in explicitly below, instead of repeating the literal in every block.
#
# Note these are cluster *data* (the Vault address the roles and OIDC config point at), not provider connection config — the vault provider still reads
# VAULT_ADDR from the environment (see providers.tf).
locals {
  # The address clients reach the server on, which the OIDC role lists as its UI callback. The
  # default workspace is Vault (8200); the `openbao` workspace is OpenBao, beside it on 8300.
  vault_address      = "https://vault.i.falconindy.com:${terraform.workspace == "openbao" ? 8300 : 8200}"
  oidc_discovery_url = "https://id.falconindy.com"
}
