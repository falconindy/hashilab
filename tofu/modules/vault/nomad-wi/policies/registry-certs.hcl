# Used by the docker-registry job (role docker-registry) to issue the TLS cert
# for its own listener straight from pki_int via pkiCert. The pki_int `registry`
# role itself limits what names can be signed.
path "pki_int/issue/registry" {
  capabilities = ["update"]
}
