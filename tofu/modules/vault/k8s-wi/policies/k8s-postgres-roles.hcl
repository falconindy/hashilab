# Used by the Vault Secrets Operator for the shared PostgreSQL cluster's roles (role
# k8s-postgres-roles, k8s/apps/postgres/roles.yaml): it reads each app's database password, which
# the app's own namespace reads from the same place, so there is one copy. `+` is one path segment:
# this reaches kv/apps/<app>/db and none of an app's other secrets.
path "kv/data/apps/+/db" {
  capabilities = ["read"]
}
