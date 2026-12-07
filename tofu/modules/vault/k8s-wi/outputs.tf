output "auth_method_path" {
  description = "Mount path of the JWT auth method for Kubernetes workload identity into Vault."
  value       = vault_jwt_auth_backend.k8s_workloads.path
}

output "auth_method_accessor" {
  description = "Accessor of the jwt-k8s mount. The k8s-workloads policy embeds this string; exposed so a drift check is easy."
  value       = vault_jwt_auth_backend.k8s_workloads.accessor
}

output "role_names" {
  description = "Names of the JWT roles managed here."
  value       = keys(vault_jwt_auth_backend_role.this)
}
