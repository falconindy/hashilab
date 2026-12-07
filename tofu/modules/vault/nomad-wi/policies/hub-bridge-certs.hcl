# Used by the hub-bridge job (role hub-bridge) to issue the TLS cert for its own
# listeners straight from pki_int via pkiCert. The pki_int `hub-bridge` role itself
# limits what names can be signed (hub-bridge.service.home only).
path "pki_int/issue/hub-bridge" {
  capabilities = ["update"]
}
