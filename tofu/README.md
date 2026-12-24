# tofu/ — declarative OpenBao control plane

OpenTofu configuration that manages the OpenBao control plane declaratively (OpenBao is
API-compatible with Vault, so the `vault` provider drives it): the
SSH client CA, OIDC login and the Kubernetes
workload-identity roles. State tracking
gives idempotence and drift detection; the key-generating steps are fenced behind a `bootstrap` flag so
day-to-day runs can't regenerate a live CA.

Modules live under `modules/vault/`, and the block labels carry the same
namespace (`module.vault_ssh`, `module.vault_oidc`, …).

## Modules

The SSH client CA:

- `modules/vault/ssh` — the `ssh-client-signer` mount, the CA signing keypair, and
  the `admin` signing role. (Signing is authorized by the `admin` Vault policy,
  which has `path "*"`; there's no dedicated lower-privilege SSH-signing policy.)

Vault OIDC login:

- `modules/vault/oidc` — the `oidc` auth method (Pocket-ID discovery + client
  creds + `default_role`) and its `admin` role. This is an auth method, not a
  secrets engine: **no key material, so no `bootstrap` gate** — it's pure,
  idempotent config and always managed. The Pocket-ID client id/secret are the
  only inputs, passed in as sensitive variables (below).

Policies:

- `policies.tf` (root) — reconciles Vault ACL policies from `tofu/policies/vault/*.hcl`,
  one resource per file via `for_each`. The policy name is the filename minus `.hcl`; add
  or remove a file to add or remove the policy. tofu only deletes policies backed by a file
  here and never touches built-ins (`default`/`root`). A policy
  attached by exactly one module, as an implementation detail of it, is **owned by that
  module** instead (its `.hcl` lives in the module's `policies/` dir): the `k8s-` policies
  in `modules/vault/k8s-wi`. The only policy at the root is
  `admin` (a near-root policy for the solo sysadmin, attached to the OIDC login) — the one
  policy that is genuinely cross-cutting and not owned by a single module.

## Auth

The provider's address is in the config (`local.vault_address`), so `VAULT_ADDR` is not needed and
a stale one is ignored. Only the token comes from outside: `~/.vault-token`, which `bao login` writes
(or `VAULT_TOKEN`):

```bash
export BAO_ADDR=https://vault.i.falconindy.com:8200
bao login -method=oidc            # passkey -> admin token, written to ~/.vault-token
```

The OIDC module needs the Pocket-ID "Vault" client's credentials, and reads them from OpenBao
itself (`kv/pocket-id/vault`: `oidc_client_id`, `oidc_client_secret`) with the token above. There is
no file to generate. They are read as an ephemeral resource and written through the auth backend's
write-only attributes, so neither the plan nor the state ever holds them. See **OIDC credentials**
below for seeding/rotation.

## OIDC credentials (seed once, rotate in Pocket-ID)

tofu configures the _consumer_ side of OIDC (OpenBao reading the client
secret); it cannot mint the secret — Pocket-ID issues it and shows it once, and
`kv/pocket-id/vault` in OpenBao is where it is kept. The flow, for the "Vault" client:

1. In the Pocket-ID admin UI, open the client and **regenerate its secret**. Copy
   the new value.
2. Store it: `bao kv patch kv/pocket-id/vault oidc_client_secret=...`.
3. Raise `local.oidc_client_version` in `main.tf` by one. The write-only attributes cannot be
   compared, so that number is the only thing that tells tofu the credential moved. The next
   `bin/tofu-state plan` then shows the OIDC backend changing; apply it and the new secret is
   written into the OpenBao OIDC config, so both sides match again.
4. Verify the login still works (`bao login -method=oidc`).

OpenBao does not return the client secret on read, and tofu never keeps it, so nothing but that
number is compared. (Do not leave it unset or 0: the provider then sends no secret at all and
OpenBao refuses the write.) After an import the first plan shows the backend wanting to write the
credential once; that is expected, it is how the value is asserted.

A caveat: this reads the credential with your token, so a broken OIDC login can be repaired only
with a token you already hold (or the root token, RUNBOOK.md) — the same as before, when the file
came from the same place.

## Workspace

State lives in Postgres on the bastion (`bin/tofu-state`), in the `default` workspace; there is only
that one. (The retired Vault's resources were in it until 2026-12, and OpenBao's lived in a second
`openbao` workspace until it was folded in: `state push` of its state over `default`, then
`workspace delete`.) The SSH CA is deliberately **not** in the state: it was minted once, and the
resource was `state rm`'d so that `bootstrap = false` is a no-op for it, as the section below
describes. The CA resource keeps `prevent_destroy` as a second guard: if it is ever in state again,
a plan that drops it stops with an error.

## The `bootstrap` flag (the safety gate)

The SSH CA signing keypair is the only destructive-if-misapplied part. It's gated
behind `var.bootstrap`, **default false**. So by default a plan/apply only manages
mounts, roles, and config (all idempotent, all importable) and can never propose
regenerating the SSH CA, which would detonate trust across the fleet (nodes trust
the SSH CA at `/etc/ssh/trusted-user-ca-keys.pem`).

- Existing cluster: leave `bootstrap = false` and `import` (below).
- Green field: set `bootstrap = true` for the initial apply that mints the SSH CA.

## Green field (nothing exists yet)

One apply builds the SSH CA:

```bash
tofu -chdir=tofu init
tofu -chdir=tofu plan  -var bootstrap=true
tofu -chdir=tofu apply -var bootstrap=true
```

After the CA exists, drop the flag back to false for subsequent runs.

## Existing cluster — IMPORT, do not apply blind

This engine already exists and is trusted everywhere. With `bootstrap=false`
(the default) the key-generating resource isn't in the plan at all, so there's
no re-mint risk — but you still must import the mount/role so the plan diffs
against reality instead of proposing to create them:

```bash
cd tofu && tofu init

# ── SSH client-cert CA (ssh-client-signer) ──
tofu import 'module.vault_ssh.vault_mount.ssh' ssh-client-signer
tofu import 'module.vault_ssh.vault_ssh_secret_backend_role.admin' ssh-client-signer/roles/admin
# The CA keypair (vault_ssh_secret_backend_ca) is bootstrap-gated and not
# imported — its private half isn't readable, so it's treated as cold-start-only
# like any key material.

# ── OIDC auth method (oidc) ──
tofu import 'module.vault_oidc.vault_jwt_auth_backend.oidc'      oidc
tofu import 'module.vault_oidc.vault_jwt_auth_backend_role.role' auth/oidc/role/admin
# Vault never returns oidc_client_secret on read, so right after import the next
# plan shows the backend wanting to (re)write the secret from your TF_VAR — that's
# expected and harmless, it just re-asserts the value you already supplied.

# ── Root ACL policies ── only `admin` is at the root; module-owned
# policies are imported in their module's block (vault_k8s_wi). Import ID is the policy name:
tofu import 'vault_policy.this["admin.hcl"]' admin
```

The SSH CA's key-generating resource models a one-shot _action_, not readable
state — it has nothing to import, which is why it's gated behind `bootstrap` and
simply absent from an existing-cluster plan.

## Resources by module

What each module manages. Resources marked _bootstrap_ only exist when
`bootstrap = true`.

### modules/vault/ssh

- `vault_mount.ssh` — the `ssh-client-signer` mount
- `vault_ssh_secret_backend_ca` — the CA signing keypair (_bootstrap_)
- `vault_ssh_secret_backend_role` — the `admin` `key_type=ca` role

### modules/vault/oidc

- `vault_jwt_auth_backend` — the `oidc` method (`type = "oidc"`, discovery + client creds + `default_role`)
- `vault_jwt_auth_backend_role` — the `admin` role (`role_type = "oidc"`)

### policies.tf (root)

Cross-cutting / human-facing policies only; a policy attached by a single module
(as its implementation detail) is owned by that module instead — see the
`modules/vault/k8s-wi` section.

- `vault_policy.this` — one per `policies/vault/*.hcl` (`for_each`; just `admin`)

## State backend

State lives in a Postgres on the bastion, provisioned by `roles/tofu_state` (not
by tofu: it has to exist first). The server listens on its unix socket only, and
`bin/tofu-state` reaches it through `ssh -L` as `root`, so authentication is your
SSH login (Vault-signed cert, or the break-glass key) and `pg_hba` maps it to the
`tofu` role with `peer` auth: no password, no LAN port, no TLS cert. Run every
tofu command through the wrapper. It needs a cert that permits port forwarding,
which the Vault SSH role grants by default (`bin/vault-ssh-agent`; the
break-glass FIDO2 key needs nothing):

```bash
bin/tofu-state plan
bin/tofu-state apply
```

A nightly `pg_dump` (`tofu-state-backup.timer`) writes to `/clusterdata/tofu-state`,
30 days kept. To restore: `pg_restore --clean --dbname=tofu_state <dump>` as the
`postgres` user on the bastion.
