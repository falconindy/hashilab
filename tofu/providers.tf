# The Vault provider reads VAULT_ADDR and VAULT_TOKEN from the environment. Log
# in first:
#
#   vault login -method=oidc            # passkey -> admin token
#   export VAULT_ADDR=https://vault.i.falconindy.com:8200
#   tofu -chdir=tofu plan
#
# No credentials are hardcoded here on purpose.
provider "vault" {}
