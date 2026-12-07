# Used by the k3s internal Traefik (VaultPKISecret in the traefik namespace) to issue
# its *.service.home wildcard straight from pki_int, exactly as the Nomad traefik job
# does with pkiCert. The pki_int `traefik` role itself limits what names can be
# signed. Attached only to the k8s-traefik-certs role, which is pinned to the
# traefik-certs ServiceAccount in the traefik namespace.
path "pki_int/issue/traefik" {
  capabilities = ["update"]
}
