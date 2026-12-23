# The address is set here (local.vault_address, the OpenBao API), so VAULT_ADDR in the environment
# does not matter. The token is the only thing read from outside: VAULT_TOKEN, or the file
# `bao login` writes (~/.vault-token). Log in first:
#
#   BAO_ADDR=https://vault.i.falconindy.com:8200 bao login -method=oidc   # passkey -> admin token
#   tofu -chdir=tofu plan
#
# No credentials are hardcoded here on purpose.
provider "vault" {
  address = local.vault_address
}
