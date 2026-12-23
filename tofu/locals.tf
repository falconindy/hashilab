# Single source of truth for values shared across modules. Terraform locals and
# variables do NOT cross module boundaries, so each module still declares its own
# input (that's module encapsulation) — but the *value* lives here once and is
# passed in explicitly below, instead of repeating the literal in every block.
#
# The Vault address is both cluster data (the OIDC role's UI callback) and the provider's address
# (providers.tf).
locals {
  # The address clients reach the server on (OpenBao's API port): the provider connects to it and
  # the OIDC role lists it as its UI callback.
  vault_address      = "https://vault.i.falconindy.com:8200"
  oidc_discovery_url = "https://id.falconindy.com"
}
