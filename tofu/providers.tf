# The Vault provider reads VAULT_ADDR and VAULT_TOKEN from the environment. Log
# in first:
#
#   vault login -method=oidc            # passkey -> admin token
#   export VAULT_ADDR=https://vault.i.falconindy.com:8200
#   tofu -chdir=tofu plan
#
# No credentials are hardcoded here on purpose.
provider "vault" {}

# The Nomad provider reads NOMAD_ADDR and NOMAD_TOKEN from the environment. Nothing is
# configured with it any more: it stays only so the apply that destroys what Nomad owned (the
# OIDC auth method, the ACL policies, the Vault engine's management token) can reach the API,
# which needs a Nomad *management* token:
#
#   export NOMAD_ADDR=https://nomad.service.home:4646
#   export NOMAD_TOKEN=<a Nomad management token>
#
# It goes, with its entry in versions.tf, once that apply is done.
provider "nomad" {}

# The Consul provider reads CONSUL_HTTP_ADDR, CONSUL_HTTP_TOKEN and CONSUL_CACERT
# from the environment. It drives the Consul ACL layer (policies, the anonymous-
# token attachment, the daemon tokens, the nomad-workloads auth method + binding
# rules) and mints the dedicated management token the Vault Consul secrets engine
# uses. Creating tokens / auth-methods / binding-rules is ACL administration, so
# CONSUL_HTTP_TOKEN must be a *management* token (bin/supercow, or the
# bootstrap token during initial bring-up):
#
#   export CONSUL_HTTP_ADDR=https://consul.service.home:8501
#   export CONSUL_CACERT=/etc/ssl/certs/home.pem
#   export CONSUL_HTTP_TOKEN=<a Consul management token>
#
# Scheme caveat: the provider parses the scheme from CONSUL_HTTP_ADDR; if yours
# lacks it, also set CONSUL_HTTP_SSL=true. No credentials are hardcoded here.
provider "consul" {}
