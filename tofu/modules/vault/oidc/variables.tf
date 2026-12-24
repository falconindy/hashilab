variable "vault_address" {
  description = "External URL of the Vault cluster, used to build the UI redirect URI. Deployment-specific: required, no default."
  type        = string
}

variable "oidc_discovery_url" {
  description = "Issuer / OIDC discovery URL (Pocket-ID). Deployment-specific: required, no default."
  type        = string
}

variable "oidc_client_id" {
  description = "OIDC client ID from the Pocket-ID \"Vault\" client, read from OpenBao by the root module. Ephemeral: written through a write-only attribute, never stored."
  type        = string
  ephemeral   = true
}

variable "oidc_client_secret" {
  description = "OIDC client secret from the Pocket-ID \"Vault\" client, read from OpenBao by the root module. Ephemeral: written through a write-only attribute, never stored."
  type        = string
  sensitive   = true
  ephemeral   = true
}

variable "oidc_client_version" {
  description = "Raise by one after the credentials change in OpenBao. Write-only attributes cannot be compared, so a new number is what makes tofu write them again (it must be 1 or more: the provider sends the secret only while it is set)."
  type        = number
}
