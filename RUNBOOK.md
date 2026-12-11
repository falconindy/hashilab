# RUNBOOK

Break-glass and incident procedures for the homelab. Keep this readable without
a working cluster — during an incident the fancy tooling may be what's broken.

## Regenerate a Vault root token

Vault uses **GCP KMS auto-unseal** with **Shamir recovery keys** (`gcpckms`
seal, recovery threshold **3 of 5**). The root token is normally revoked; this
ceremony reconstructs one on demand. It is authorized by the **recovery keys**,
not unseal keys, and runs **unauthenticated** — that's the point of break-glass.

Prerequisite: 3 of the 5 recovery shares, retrievable offline. If those are
lost, root is unrecoverable. Auto-unseal means you never otherwise touch these
keys, so periodically confirm they still exist and are readable.

```bash
export VAULT_ADDR=https://vault.service.home:8200

# 1. Start the ceremony. Note the printed Nonce and OTP.
vault operator generate-root -init

# 2. Submit recovery shares against that nonce until 3 are in. Each holder runs
#    this on their own machine; solo, run it three times with a different share
#    each time. The third submission prints an "Encoded Token".
vault operator generate-root -nonce=<nonce>   # paste a recovery key when prompted

# 3. Decode the encoded token with the OTP from step 1 to get the real token.
vault operator generate-root -decode=<encoded-token> -otp=<otp>
```

When done with whatever required root, **revoke it again** — root tokens have no
TTL, and a forgotten one is the liability this setup exists to avoid:

```bash
vault token revoke <token>
```

Useful around the edges:

- `vault operator generate-root -status` — inspect an in-progress ceremony.
- `vault operator generate-root -cancel` — abort. Always cancel a botched
  attempt before re-running `-init`; a stale ceremony rejects a fresh start.
- `vault operator generate-root -init -pgp-key=keybase:<user>` — encrypt the
  encoded token to a PGP key instead of using an OTP; decrypt with `gpg`.

Day-to-day admin access does not use root — see [OIDC login](#) via Pocket-ID
(`bin/vault-build-oidc`) and the `admin` policy (`admin.hcl`).

## Rotate a gossip encryption key (Consul or Nomad)

Serf gossip is encrypted with a single **symmetric key shared by every agent** in a
pool — for Consul, every agent (servers, Debian clients, the NAS); for Nomad, only the
servers gossip. Unlike the TLS certs it is not per-node and not reissued: it's rotated
in place through the **keyring**, which holds several keys at once so the pool can
decrypt both old and new traffic during the change. The live key lives in each agent's
persisted keyring (`data_dir/serf/`) and propagates over gossip.

The `encrypt = "..."` line in config is the **current primary, read from Vault KV**
(`kv/consul/gossip`, `kv/nomad/gossip`) by Ansible at deploy time. But **running agents
ignore it** — the persisted keyring is authoritative once initialized; `encrypt` only
seeds a from-scratch agent. Two consequences:

- **Rotating the running fleet is the keyring ceremony below, not an Ansible run.**
- You `vault kv put` the new key as _part of_ that ceremony, so the next from-scratch
  node bootstraps on the current key. Keep Vault equal to the live primary.

You rarely need this — a suspected key exposure, or periodic hygiene. `bin/supercow`
drops you in a subshell holding both the Consul and Nomad management tokens the keyring
ops require.

### Consul

```bash
export CONSUL_HTTP_ADDR=https://consul.service.home:8501
export CONSUL_CACERT=/etc/ssl/certs/home.pem

old=$(vault kv get -field=key kv/consul/gossip)   # capture before overwriting
new=$(consul keygen)
vault kv put kv/consul/gossip key="$new"          # so future from-scratch nodes bootstrap on it

consul keyring -install "$new"   # add to every agent's keyring (not yet primary)
consul keyring -list             # GATE: every key at [N/N] per pool before continuing
consul keyring -use "$new"       # make it primary (agents encrypt outbound with it)
consul keyring -remove "$old"    # drop the old key everywhere
consul keyring -list             # confirm one key, at [N/N]
```

### Nomad

Only the servers gossip. Same shape, using the `NOMAD_TOKEN` supercow also set:

```bash
old=$(vault kv get -field=key kv/nomad/gossip)
new=$(nomad operator gossip keyring generate)   # same key format as consul keygen
vault kv put kv/nomad/gossip key="$new"

nomad operator gossip keyring install "$new"
nomad operator gossip keyring list              # GATE: all servers hold it
nomad operator gossip keyring use "$new"
nomad operator gossip keyring remove "$old"
nomad operator gossip keyring list
```

Safety notes:

- **Never `remove` until `list` shows the new key at full count in every pool.** The
  keyring reaches agents over gossip, so an unreachable one silently misses the install
  and drops out when the old key goes. Re-run `install` to re-add it first.
- No per-node SSH is needed — keyring changes propagate through the mesh, the NAS
  included. Consul runs a single `global` datacenter (one LAN pool, no separate WAN).
- **The Vault write is not the rotation.** Writing `kv/*/gossip` and re-deploying config
  does not re-key running agents (they ignore `encrypt`) — the keyring ceremony does.
  Conversely, a _new_ node now joins with no manual step: Ansible renders the live key.
- The next `ansible-playbook` run renders the new `encrypt` and, because the value
  changed, flags a Consul/Nomad rolling restart. It's harmless (the keyring already
  rotated) — run it at leisure or skip it.

First-time setup (before the roles can render these): seed each secret with the current
live primary and bound its history —
`vault kv put kv/consul/gossip key=<current>` (likewise `kv/nomad/gossip`), then
`vault kv metadata put -max-versions=3 kv/consul/gossip` (likewise Nomad).

## Rotate the pki_int / pki_int_internal intermediate CAs

Rotates the intermediate CA certs themselves — the certs `pki` (the root)
issues to `pki_int` and `pki_int_internal`. These are 5-year-TTL CA certs with
no automatic renewal, so rotating one is a manual, live-cluster procedure.
(Leaf certs issued _by_ those intermediates — Traefik's `*.service.home`
certs, the Consul/Nomad/Vault/omada-controller daemon certs — already
auto-rotate on their own and aren't covered here.)

The root (`pki`)'s own cert is a separate, larger-blast-radius operation —
it's the trust anchor baked into `/etc/ssl/certs/home.pem` on every node, so
rotating it means re-establishing trust fleet-wide. See [Rotate the pki root
CA (cross-signing)](#rotate-the-pki-root-ca-cross-signing) below.

tofu only ever touches an intermediate's cert as a one-shot bootstrap action
(`vault_pki_secret_backend_intermediate_cert_request` →
`..._root_sign_intermediate` → `..._intermediate_set_signed`, gated by
`var.bootstrap`) — after bootstrap it's never touched again, and it's not in
`tofu/README.md`'s import list either. Live rotation replays that chain by
hand, against the mount's existing role/config which tofu still owns.

Do this for the 5-year TTL running out, or a suspected intermediate-key
compromise — not routine. Pick the mount and repeat for the other if needed;
they're independent.

```bash
export VAULT_ADDR=https://vault.service.home:8200
mount=pki_int_internal   # or pki_int
cn="home Vault Intermediate Authority [Internal]"  # match main.tf's common_name for the mount

# Preflight: note the current default issuer so you can tell old from new.
vault read -field=default "$mount/config/issuers"

# 1. New intermediate keypair + CSR. Private key never leaves Vault.
vault write -format=json "$mount/intermediate/generate/internal" \
  common_name="$cn" | jq -r .data.csr > /tmp/$mount.csr

# 2. Root signs it, off the same issuer tofu used (modules/vault/pki's
#    local.issuer_name, "root-2026").
vault write -format=json pki/issuer/root-2026/sign-intermediate \
  csr=@/tmp/$mount.csr format=pem_bundle ttl=43800h \
  | jq -r .data.certificate > /tmp/$mount.new.pem

# 3. Import — adds a NEW issuer alongside the old one, does not replace it.
vault write -format=json "$mount/intermediate/set-signed" \
  certificate=@/tmp/$mount.new.pem | tee /tmp/$mount.import.json
new_issuer=$(jq -r '.data.imported_issuers[0]' /tmp/$mount.import.json)

# GATE: confirm the new issuer looks right before cutting over.
vault read "$mount/issuer/$new_issuer"

# 4. Cut new leaf/ACME issuance over to it.
vault write "$mount/config/issuers" default="$new_issuer"
```

Nothing on any node needs to change: `/etc/ssl/certs/home.pem` is only the
root, and leaf certs bundle whichever intermediate actually issued them — old
leaves stay valid as long as the old issuer is still present in the mount.
Existing leaf certs roll onto the new intermediate as they naturally renew
(vault-agent's 32-day lease cycle, Traefik's ACME renewal) — no forced action
needed.

**Cleanup ordering:** leave the old issuer in the mount until every leaf cert
that could have been signed by it has since rotated — a full 32-day cycle plus
margin, tracked per node/service rather than assumed. Only then:

```bash
vault delete "$mount/issuer/<old-issuer-id>"
```

Deleting a still-referenced issuer breaks every leaf cert it signed — the same
"clean rollback into an outage" trap as the Connect CA cleanup below.

## Rotate the pki root CA (cross-signing)

The larger-blast-radius sibling of the above: `pki`'s own root cert, not just
what it signs. 10-year TTL, and it's the trust anchor baked into
`/etc/ssl/certs/home.pem` on every node (via the `trust` role), so a naive
swap invalidates every mTLS handshake fleet-wide the instant it lands. **Cross-
signing decouples "generate the new root" from "everyone trusts it"**: the
intermediates keep their existing keys and just pick up a second signature
from the new root, so leaf certs already issued (and the leaf-issuing keys
themselves) are untouched throughout — you control the fleet-wide trust
rollout and the cutover as two separate, reversible steps instead of one
flag day. Rare — a root nearing its 10-year TTL, or a suspected root-key
compromise.

`pki_int_connect` (Consul's mesh CA intermediate) isn't rotated by this
procedure the way `pki_int`/`pki_int_internal` are — but it's not immune to
it either. Consul's Vault CA provider config (see [Migrate Consul Connect to
the Vault CA provider](#migrate-consul-connect-to-the-vault-ca-provider)
below) has no pinned `issuer_ref`: `RootPKIPath: "pki/"` means Consul always
signs its intermediate against whatever `pki`'s **current default issuer**
is at request time. So flipping that default — the root mount's own
`config/issuers` write, down in cleanup below — silently changes what
Consul gets _the next time it rotates its own intermediate_, on Consul's
own schedule, using Consul's own internal cross-sign (old intermediate →
new intermediate) for sidecar continuity — a separate mechanism from the
Vault-level cross-sign this procedure does for `pki_int`/`pki_int_internal`.
Mesh trust itself is unaffected by the fleet trust-store staging below —
sidecars trust whatever Consul's own Connect CA roots API serves them, not
`/etc/ssl/certs/home.pem` — but don't leave the pickup to chance: the
cleanup step forces and confirms it explicitly.

```bash
export VAULT_ADDR=https://vault.service.home:8200

# 1. New root, in the SAME pki mount — multi-issuer, doesn't touch root-2026.
#    Distinct common_name/issuer_name so the two are unmistakable side by side.
#    This is NOT the endpoint tofu's bootstrap resource uses (that one assumes
#    a green-field mount); this is the add-a-second-root path.
vault write pki/issuers/generate/root/internal \
  common_name="home 2031" issuer_name="root-2031" ttl=87600h
```

```bash
# 2. Cross-sign each intermediate's EXISTING cert under the new root — same
#    key (key_ref), same subject, just a second signature. Repeat per mount.
mount=pki_int_internal   # or pki_int
cn="home Vault Intermediate Authority [Internal]"   # main.tf's common_name — must match exactly

old_issuer=$(vault read -field=default "$mount/config/issuers")
key_ref=$(vault read -field=key_id "$mount/issuer/$old_issuer")

vault write -format=json "$mount/intermediate/cross-sign" \
  key_ref="$key_ref" common_name="$cn" | jq -r .data.csr > /tmp/$mount.xsign.csr

vault write -format=json pki/issuer/root-2031/sign-intermediate \
  csr=@/tmp/$mount.xsign.csr format=pem_bundle ttl=43800h \
  | jq -r .data.certificate > /tmp/$mount.xsign.pem

vault write -format=json "$mount/intermediate/set-signed" \
  certificate=@/tmp/$mount.xsign.pem | tee /tmp/$mount.xsign-import.json
new_issuer=$(jq -r '.data.imported_issuers[0]' /tmp/$mount.xsign-import.json)

# Vault won't detect a cross-signed pair on its own — tell it about both paths.
vault patch "$mount/issuer/$old_issuer" manual_chain=self,root-2026,"$new_issuer",root-2031
vault patch "$mount/issuer/$new_issuer" manual_chain=self,root-2031,"$old_issuer",root-2026
```

```bash
# GATE: confirm both chains verify before anything client-facing changes.
vault pki verify-sign pki/issuer/root-2031 "$mount/issuer/$new_issuer"   # new pair
vault pki verify-sign pki/issuer/root-2026 "$mount/issuer/$old_issuer"   # old pair, unchanged
```

Roll trust out to the fleet **before** cutting anything over. The `trust`
role only ever syncs the mount's _current default_ issuer (`pki/cert/ca`), so
mid-rotation you stage both roots into `home.crt` by hand — Debian's local-CA
mechanism accepts multiple concatenated PEM certs in one file:

```bash
vault read -field=certificate pki/issuer/root-2026 >  /tmp/home-dual.crt
vault read -field=certificate pki/issuer/root-2031 >> /tmp/home-dual.crt

ansible all:\!synology -i inventory/hosts.yml -m ansible.builtin.copy \
  -a "src=/tmp/home-dual.crt dest=/usr/local/share/ca-certificates/home.crt mode=0644" --become
ansible all:\!synology -i inventory/hosts.yml -m ansible.builtin.command \
  -a "update-ca-certificates" --become
```

`nasty` needs the same treatment through its own path — `roles/synology/tasks/
main.yml` renders a single-issuer `home-ca.pem` the same way the `trust` role
does; push the dual-cert bundle there by hand too (its role has the same
one-issuer limitation).

Once every node trusts both roots, cut new leaf/ACME issuance over to the
cross-signed intermediate:

```bash
vault write "$mount/config/issuers" default="$new_issuer"
```

Existing leaf certs are unaffected (same intermediate key underneath either
cert) and roll onto the new chain as they naturally renew — same as
intermediate rotation, no forced action needed.

**Cleanup, once every leaf has cycled onto the new chain** (a full 32-day
cycle plus margin) **and `home.crt` has been rolled back to just root-2031**
(re-run the `trust` role — it'll now pick up `pki/cert/ca` = root-2031 on its
own):

```bash
vault write pki/config/issuers default=root-2031   # root mount's own default
```

This is also the point where `pki_int_connect` picks up the new root — see
the caveat above. Don't leave that to Consul's own timing; force it and
check before going further:

```bash
supercow   # CONSUL_HTTP_TOKEN = mgmt
export CONSUL_HTTP_ADDR=https://consul.service.home:8501
export CONSUL_CACERT=/etc/ssl/certs/home.pem

# Re-apply the SAME provider config Consul already has — forces it to
# regenerate its intermediate now, against pki's new default, instead of
# whenever it next decides to on its own.
consul connect ca get-config > /tmp/ca-config.current.json
consul connect ca set-config -config-file=/tmp/ca-config.current.json

# GATE: the new pki_int_connect intermediate (signed under root-2031) is
# Active; Consul's own cross-signed prior intermediate is still listed so
# in-flight sidecars aren't broken mid-rollout.
curl -s --cacert "$CONSUL_CACERT" -H "X-Consul-Token: $CONSUL_HTTP_TOKEN" \
  "$CONSUL_HTTP_ADDR/v1/connect/ca/roots" | jq '{ActiveRootID, Roots: [.Roots[] | {Name, Active}]}'
```

Only once that settles — the mesh no longer needs `root-2026` — is it safe
to remove it:

```bash
vault delete "$mount/issuer/$old_issuer"   # the pre-rotation pki_int/pki_int_internal cert
vault delete pki/issuer/root-2026          # the old root itself
```

Same "clean rollback into an outage" trap as the intermediate cleanup above:
don't delete an issuer anything might still be presenting.

## Migrate Consul Connect to the Vault CA provider

Switches Connect's mesh CA from the built-in provider (root key in Consul's Raft)
to Vault (`pki` root + the `pki_int_connect` intermediate Consul manages). The
Vault side is tofu (`module.vault_pki_int_connect`); this is the live-cluster
cutover, which is **not** a tofu resource — editing `server.hcl` alone does
nothing on a running cluster (Consul reads `ca_config` from the agent file only
at first bootstrap; after that the CA config lives in Consul state and changes
only via `consul connect ca set-config`).

Prereqs: `tofu apply` has created the mount/policy/role and stashed `role_id`;
the consul role has been deployed so `server.hcl` carries the matching block (so
a rebuilt server comes up on Vault too). Do the cutover in a maintenance window.

```bash
supercow                                  # CONSUL_HTTP_TOKEN = mgmt, VAULT_TOKEN set
export CONSUL_HTTP_ADDR=https://consul.service.home:8501
export CONSUL_CACERT=/etc/ssl/certs/home.pem

# The CA CLI is only get-config/set-config — the roots live on the HTTP API.
# Helper to list them (which root is Active + what's still in the trust bundle):
ca_roots() { curl -s --cacert "$CONSUL_CACERT" -H "X-Consul-Token: $CONSUL_HTTP_TOKEN" \
  "$CONSUL_HTTP_ADDR/v1/connect/ca/roots" | jq '{ActiveRootID, Roots: [.Roots[] | {Name, Active}]}'; }

# Pre-flight — capture the rollback target and a safety net.
consul connect ca get-config > /tmp/ca-config.before.json   # the built-in config, verbatim
consul snapshot save connect-ca-preflight.snap
ca_roots                                                     # note the current Active root

# Build the Vault provider config. role_id is the one tofu stashed.
role_id=$(vault kv get -field=role_id kv/consul/connect-ca)
cat > /tmp/ca-config.vault.json <<EOF
{
  "Provider": "vault",
  "Config": {
    "Address": "https://vault.service.home:8200",
    "RootPKIPath": "pki/",
    "IntermediatePKIPath": "pki_int_connect/",
    "AuthMethod": {
      "Type": "approle",
      "MountPath": "approle",
      "Params": { "role_id": "$role_id" }
    }
  }
}
EOF

consul connect ca set-config -config-file=/tmp/ca-config.vault.json

# GATE: the Vault-issued root is now Active, and the old built-in root is still
# in the trust bundle (cross-signed) so existing leaf certs stay valid.
ca_roots                              # Vault root Active=true; built-in root still listed (Active=false)
consul connect ca get-config          # Provider = vault
```

Then watch Envoy/xDS settle across the fleet (this is the same failure surface as
the WI-token TTL incident — leaf issuance breaking shows up as xDS "ACL not
found" churn). Consul cross-signs the new intermediate from the old CA, so a
healthy cutover is zero-downtime.

### Rollback

The Vault-side `tofu apply` is inert until the cutover points Consul at it, so
before the `set-config` there's nothing to undo. After it, replay the captured
built-in config:

```bash
supercow
consul connect ca set-config -config-file=/tmp/ca-config.before.json
ca_roots                              # built-in root Active again; Vault root still listed (Active=false)
```

This cross-signs the returning built-in root **from the currently-active Vault
CA**, so it's zero-downtime _as long as Vault is reachable_. If you're rolling
back because Vault is down, cross-signing isn't possible — force it, accepting a
brief mesh-wide disruption until every proxy has the new root:

```bash
consul connect ca set-config -config-file=/tmp/ca-config.before.json -force-without-cross-signing
```

`consul snapshot restore connect-ca-preflight.snap` is the last resort — it
rewinds **all** Consul state, not just the CA, so reserve it for a wedged control
plane.

**Vault cleanup ordering:** after a rollback, leave `pki_int_connect` and the
`consul-connect-ca` role/policy in place until `ca_roots` no longer lists the
Vault root (it drops out once its leaf certs have rotated away). Only then `tofu
destroy` the module — deleting the mount while its certs are still in the trust
bundle turns a clean rollback into an outage.

## Bootstrap or grow the k3s cluster

k3s runs alongside Nomad on the `k3s_servers` hosts (embedded etcd, Cilium as the
CNI). The `k3s` role installs and configures it and **enables but never starts**
it: the first server has to come up before the others can join, and a running
server is only restarted by hand, one at a time, so etcd keeps quorum.

```bash
# 1. Once: the shared join token. Every server reads it from here.
vault kv put kv/k3s/token token="$(openssl rand -hex 32)"

# 2. Converge the host(s). Firewall first, so the new ports are open before k3s
#    tries to use them.
ansible-playbook site.yml -i inventory/hosts.yml --tags firewall,k3s -l nomad0.node.home

# 3. Start the FIRST server (k3s_init_host: first host under k3s_servers).
ssh nomad0.node.home systemctl start k3s

# 4. GATE: the node is NotReady until Cilium is up (it installs itself from the
#    HelmChart manifest the role dropped in /var/lib/rancher/k3s/server/manifests).
ssh nomad0.node.home kubectl get nodes
ssh nomad0.node.home kubectl -n kube-system get pods

# 5. Growing to three servers: uncomment nomad1/nomad2 under k3s_servers in
#    inventory/hosts.yml, converge them, and start k3s on each ONE AT A TIME,
#    waiting for `kubectl get nodes` to show it Ready before the next.
```

`k3s_cluster_cidr`/`k3s_service_cidr` (`inventory/group_vars/k3s_servers.yml`)
are fixed once the first server has started; changing them means rebuilding.

## Restore k3s from an etcd snapshot

For a lost or corrupted cluster datastore. A restore is disruptive and rewinds
**all** cluster state to the snapshot's moment, so use it only when the cluster
cannot be repaired in place. Nomad and Docker on the same hosts are unaffected and
must keep running.

**Where the snapshots are.** k3s writes one at 00:00 and 12:00 on each server, kept
locally in `/var/lib/rancher/k3s/server/db/snapshots/` (the last 5). The
`k3s-snapshot-copy` timer copies them to the NAS at 00:15 and 12:15 into
`/clusterdata/k3s-etcd-snapshots/<node>/`, root-only, with a 30-day retention.
Check that it is alive with `systemctl list-timers k3s-snapshot-copy.timer` and
`journalctl -u k3s-snapshot-copy`. The script also publishes the newest copy's time
through node-exporter's textfile collector
(`/var/lib/node_exporter/textfile_collector/k3s_snapshot_copy.prom`), and the
`K3sEtcdSnapshotCopyStale` alert fires if any server's newest copy is over 27 hours old
or fewer than three servers report one.

**What you need.**

- A snapshot file (a local one, or a copy from the share).
- The server join token: `vault kv get -field=token kv/k3s/token`. Snapshots hold
  the cluster CA keys, encrypted with a key derived from this token, so a snapshot
  alone is not enough to read the secrets and a restore onto a _different_ host
  needs the token. It is deliberately not stored next to the copies.

**What is lost.** Anything created after the snapshot, including objects applied
since and Secrets made by hand (for example the dark-launch certificate). The
manifests in `k8s/` are the source of truth: re-apply them afterwards.

**Steps (three servers; S1 is the one you restore on, S2 and S3 the others).**

1. Stop k3s on **all** servers with `systemctl stop k3s`. The unit uses
   `KillMode=process`, so this leaves the pods running. This role does not install
   `k3s-killall.sh` (the upstream installer creates it), so stop the remaining k3s
   container processes yourself, and **only those**: k3s's container shims run from
   `/var/lib/rancher/k3s/data/<hash>/bin/`, while Docker's (Nomad's containers) run
   from `/usr/bin` and must not be touched, so never kill shims by name.

   ```bash
   killtree() { local p; for p in "$@"; do killtree $(pgrep -P "$p"); kill -9 "$p" 2>/dev/null; done; }
   killtree $(pgrep -f '/var/lib/rancher/k3s/data/[^/]*/bin/containerd-shim')
   ps -eo args | grep -c '[k]3s/data/.*containerd-shim'   # expect 0
   ```

   **Rehearsed 2026-12-08, passed, on one node (nomad1) of three**, with Nomad's containers
   running. `systemctl stop k3s` left all 9 k3s shims (and their pods) running, as
   `KillMode=process` says it will; the snippet above then took the shim count to 0; the
   60 Docker containers kept the same IDs throughout, and Nomad was untouched. The
   `containerd` you will still see after the stop is **Docker's** (`/usr/bin/containerd`,
   started at boot), not k3s's own, which exits with k3s, so there is nothing more of k3s
   to kill, and never kill containerd by name. After `systemctl start k3s` the node was
   Ready in about 10 seconds and every pod on it was running again within about two
   minutes (a few showed `Unknown` for the first moments). What was NOT rehearsed: doing
   this on all three nodes at once, which is what a restore needs, because that stops the
   whole cluster; the quorum-safe single-node version above is the part that carried the
   risk (killing the wrong processes).

2. On S1, restore. The token and settings come from `/etc/rancher/k3s/config.yaml`;
   when restoring onto a different host, give the token as the **`K3S_TOKEN`
   environment variable** (or `--token=...`). `--token-file` is **not** honoured on
   this path: the restore fails with `server/token does not exist, please pass
--token`.

   ```bash
   K3S_TOKEN=... k3s server --cluster-reset --cluster-reset-restore-path=<snapshot>
   ```

   It logs `Managed etcd cluster membership has been reset, restart without
--cluster-reset flag now.` when done. It also leaves a `reset-flag` file that
   stops you resetting twice by accident.

   **Judge it by that log line, never by the exit status.** With the wrong token k3s
   logs `failed to save bootstrap data: bootstrap data already found and encrypted
with different token` and still **exits 0**. (That refusal is also the proof that a
   snapshot alone is useless without the token.)

   `bin/k3s-restore-rehearsal` does this whole step for real, from a share copy, in a
   throwaway container on your laptop, and checks the result against the live
   cluster; run it before trusting this procedure and after any k3s upgrade.

   **Last rehearsed: 2026-12-07, passed**, from the 12:00 copy of nomad1's snapshot:
   the restore completed with the Vault token, the restored API server came up with
   all three Node objects, the encryption config came back with a real cipher first,
   and a restored Secret (`kube-system/cilium-ca`) decrypted and matched the live
   one. The only differences from live were objects created after the snapshot. With a
   made-up token the restore was refused. Things that will look wrong but are normal
   in the log: k3s reports a successful reset as an error-level "Shutdown request
   received" line, and the restored API server logs stale kubelet and metrics
   addresses from the snapshot, which are harmless until the nodes are back.

3. On S1: `systemctl start k3s`, and wait for it to answer.
4. On S2 and S3, move the old etcd data aside, then start them **one at a time**,
   waiting for `kubectl get nodes` to show each Ready before the next. Moving
   `server/db` also takes that node's local snapshots with it, which is acceptable
   because of the copies on the share.

   ```bash
   mv /var/lib/rancher/k3s/server/db /var/lib/rancher/k3s/server/db.old-$(date +%s)
   systemctl start k3s
   ```

5. Verify (`kubectl get nodes`, the Cilium and Traefik pods), then re-apply
   anything created after the snapshot from `k8s/`. When restoring onto new hosts,
   also delete the Node objects of hosts that no longer exist, because nodes are part
   of the snapshot.

Source: the k3s `etcd-snapshot` documentation, which describes the same procedure.

## Vault raft snapshots: where they are, and restoring one

**Where they are.** A nightly snapshot at 03:12 (New York time) is written to
`/clusterdata/vault-snapshots/vault-<timestamp>.snap`, mode 600, kept 30 days. It is
taken by the `vault-snapshot` CronJob on k3s (`k8s/platform/vault-snapshot/vault-snapshot.yaml`; it replaced
the `vault` group of the Nomad `cluster-config-snapshotter` job, now removed, so the
directory is one continuous series). The job verifies each snapshot with `vault operator raft
snapshot inspect` before keeping it, and refuses to write unless the destination is the
NFS share. **Filename times are UTC for the k3s job** (`T081201` is 03:12 in New York in
winter), whereas the old Nomad job stamped local time (`T024200` is 02:42 local). Both
sort correctly day by day, and the 30-day prune uses file modification time, so the mix
is harmless; it only matters if you read a name as a wall-clock time.

**Is it alive?** The `K3sVaultSnapshotStale` alert fires if there has been no successful
run in 26 hours. By hand: `kubectl -n vault-snapshot get cronjob,jobs`, and read the log
of the latest job. To take one now, outside the schedule:

```bash
kubectl -n vault-snapshot create job --from=cronjob/vault-snapshot manual-$(date +%s)
```

**Check a file** without touching any cluster: `vault operator raft snapshot inspect
<file>`.

**Restore.** **Not rehearsed**: a real restore cannot be tried safely, because it
replaces the whole Vault state. Read the Vault documentation for `vault operator raft
snapshot restore` before relying on this. In outline: on the active node of a running,
unsealed cluster, `vault operator raft snapshot restore <file>` rewinds Vault to the
snapshot's moment (everything written since is lost). Vault seals with GCP KMS here
(`os/etc/vault.d/vault.hcl.j2`), and the snapshot is protected by the barrier key that
KMS key wraps, so a restore onto a **rebuilt** cluster needs that KMS key and the
recovery keys, and may need `-force`. Keep them somewhere that does not depend on
Vault itself. Nothing but a restore from a snapshot can bring back Vault-only
state (the PKI roots and intermediates, the SSH CA, KV secrets), which is why this is
the one backup that is checked by an alert.

## NAS snapshots of the `clusterdata` share

Every stateful service's data lives on the share, so a Btrfs snapshot of it is the
restore point for a bad migration step, a corrupted data directory or a deleted file.
Two kinds, in one hidden directory on the NAS (`/volume1/.clusterdata-snapshots`, not
exported over NFS):

- **Before a handoff:** `bin/nas-snapshot create pre-<app>` (`bin/k8s-handoff --snapshot`
  does it). These are never deleted automatically.
- **Recurring:** the script `/usr/local/bin/clusterdata-snapshot`, installed on the NAS
  by the `synology` role, takes one every day and keeps the newest 14. Its snapshots
  are named `<timestamp>-scheduled`, and it prunes only those. It is run by a DSM Task
  Scheduler task, which is **created by hand in the DSM UI** (the task registry is
  DSM's own): Control Panel > Task Scheduler > Create > Scheduled Task > User-defined
  script, user `root`, schedule daily (for example 01:00), and in the Task Settings the
  command is just `/usr/local/bin/clusterdata-snapshot`. Tick "Send run details by email"
  if you want to hear about failures. **DSM runs the task as the account that created it
  (`nasty`), whatever the "User" field says**, and a Btrfs snapshot needs root, so the
  script re-runs itself through `sudo -n` (the same sudo `bin/nas-snapshot` uses). It
  also tolerates the scheduler closing its stdout, which would otherwise mark a good
  snapshot as `Error(1)`. Both were found by running the real task, not by testing the
  script alone: `sudo synoschedtask --run id=<id> check_time=0 check_status=0` runs it
  now, and `sudo synoschedtask --get id=<id>` shows `Status: [Success]`.

Check it ran: `bin/nas-snapshot list` shows a fresh `-scheduled` entry each day. Prefer
`bin/nas-snapshot delete <name>` over `prune`, because `prune` counts every snapshot,
manual ones included.

**Restore one service's data from a snapshot.** Nothing restores automatically. Stop
the service (`bin/k8s-handoff` or `nomad job stop`), then on the NAS copy its
directory out of the snapshot over the live one (snapshots are read-only and at
`/volume1/.clusterdata-snapshots/<name>/<service>/`), and start it again.

## Consul snapshots: where they are, and restoring one

**Where they are.** A nightly snapshot at 03:27 (New York time) is written to
`/clusterdata/consul-snapshots/consul-<timestamp>.snap`, mode 600, kept 30 days. It is
taken by the `consul-snapshot` CronJob on k3s
(`k8s/platform/consul-snapshot/consul-snapshot.yaml`), which replaces the `consul` group
of the Nomad `cluster-config-snapshotter` job, so the directory is one continuous series.
Consul's `snapshot save` needs a **management** token, so each run mints one that lives
five minutes (ten at most) from the Vault role `consul/creds/snapshot`, through the
`k8s-consul-snapshotter` Kubernetes-auth role, which only that CronJob's ServiceAccount
can use. It saves with `-stale`, as the Nomad job always did: forwarding to the leader
through a follower was measured failing about one save in eight (`failed to stream
snapshot ... unexpected EOF`), the cause unknown. Each snapshot is verified with
`consul snapshot inspect` before it is kept.
**Filename times are UTC for the k3s job**, as for the Vault one.

**Is it alive?** The `K3sConsulSnapshotStale` alert fires if there has been no successful
run in 26 hours. By hand: `kubectl -n consul-snapshot get cronjob,jobs`, and read the
`snapshot` container's log of the latest job. To take one now:

```bash
kubectl -n consul-snapshot create job --from=cronjob/consul-snapshot manual-$(date +%s)
```

**Restore.** Not rehearsed. `consul snapshot restore <file>` (with a management token,
from `bin/supercow`) rewinds Consul's catalog, KV, ACLs and intentions to the snapshot's
moment, so everything written since is lost; read the Consul documentation first.
Check a file offline with `consul snapshot inspect <file>`.

## The `*.i.falconindy.com` front door

App names move to `<service>.i.falconindy.com` (K3S_MIGRATION.md, section 11.3). The k3s
Traefik is the front door for all of them; infrastructure keeps `.home` and `.consul`.
The old `<service>.service.home` names keep working beside them.

**How a request flows.** A static wildcard (the `i.falconindy.com` zone block in
`jobs/coredns.hcl`, and the same in `k8s/platform/coredns-custom`) answers every
one-label name with the MetalLB address `10.0.100.200`. The k3s Traefik serves the public
Let's Encrypt wildcard. For a service still on Nomad, its route in
`k8s/platform/front-door/routes/` passes the request over TLS to the Nomad Traefik
(`traefik.service.home`, verified against the home CA, original Host kept), whose default
rule answers to both names. For a service on k3s, its own `k8s/apps/<name>/route.yaml`
points at the pod.

**Moving a service to k3s.** Delete its file in `front-door/routes/`, add the route to
`k8s/apps/<name>/route.yaml` with the pod as backend, and add the new hostname to its old
route's `Host(...)` so both names work. Clients keep their URL: no DNS flip is needed for
the new name.

**Rolling it back.** Remove the `i.falconindy.com` block from `jobs/coredns.hcl` and
`i-falconindy.server` from `coredns-custom` (restart the k3s CoreDNS: it reads custom files
at startup only). Every client then falls back to the old names, which never stopped working.

**The dashboard is at the apex (2026-12-10).** `https://i.falconindy.com` itself serves the
homelab dashboard, which is why that name, not just the one-label wildcard, is in the
certificate and answered by the static DNS. It has no other name: `d.service.home` no longer
resolves (its DNS flip, `dns/flip/d`, is deleted) and `d.i.falconindy.com` is not served.
The Nomad job is gone (its file is in git history, `git log --diff-filter=D -- jobs/static-www.hcl`).
To serve the dashboard on a different name, change all four places together: its route, the
certificate's `dnsNames`, the static DNS in `jobs/coredns.hcl` and `coredns-custom`, and Vault's
CORS origin (`os/etc/vault.d/vault.hcl.j2`), which allows exactly one name, so the Vault panel
stays blank on any other until that is changed and Vault restarted.

**The certificate.** cert-manager issues one `*.i.falconindy.com` certificate from production
Let's Encrypt (DNS-01 through Cloudflare) into the Secret `traefik/i-falconindy-wildcard`; both
Traefik replicas serve it from the TLSStore and reload on renewal without a restart. The
Cloudflare token lives only in Vault, at `kv/k8s/cloudflare` (field `token`, zone-scoped, Zone
-> DNS -> Edit), delivered by the Vault Secrets Operator. To rotate it, write a new version
there; the Secret follows within the hour. There is deliberately no ACME contact email.

**Things that behave differently on the new names**

- **Radarr and Sonarr ask for a login.** Their `DisabledForLocalAddresses` setting treats a
  request as local only when `X-Forwarded-For` has a single entry. The Nomad Traefik trusts the
  k3s hop (so backends see the real client), which makes the header two entries (client, then
  the hop), and they then require their normal login. Decided 2026-12-09: keep the trusted
  forwarding. The old names are unchanged.
- **Home Assistant needs `trusted_proxies`.** Before it moves behind the front door, its
  `http: trusted_proxies` must include the k3s nodes (`10.0.100.100-102`) and the pod CIDR
  (`10.42.0.0/16`), or it will report a node as the client and trusted networks and `ip_ban`
  will key on the wrong address. Home Assistant, its MCP server and maramon are the last to move.
- **Vault's CORS header allows one origin.** `os/etc/vault.d/vault.hcl.j2` sets a single
  `Access-Control-Allow-Origin`, and a browser rejects a response that carries two, so the
  homelab dashboard can read Vault's health from exactly one name. It is the apex,
  `https://i.falconindy.com`, and the dashboard has no other name. Changing
  the origin restarts Vault (one server at a time, standbys first, each one unsealed again by
  the GCP KMS seal, so it needs the internet).

**Where the names do and do not resolve**

- **Resolve:** LAN clients (DHCP hands out the Nomad CoreDNS), Nomad's Docker containers, k3s
  pods, and the bastion.
- **Do not resolve:** the three dc1 nodes' own processes. They send everything except `~home` and
  `~consul` straight to Google, and that looks deliberate: CoreDNS runs on those nodes, so
  routing their lookups through it would make them depend on themselves. Nothing node-level in
  the repo calls an app by name today.
- **Devices that bypass the LAN resolver** (Android Private DNS pinned to a provider, browser
  secure DNS) cannot resolve the names, and a real domain leaks such lookups to a public
  resolver. Away from home, add a Tailscale split-DNS entry for `i.falconindy.com` pointing at
  `10.0.100.100` and `10.0.100.101` (admin console > DNS > Add nameserver > Custom, restricted
  to the domain).
- **A name looked up before the wildcard existed is cached as NXDOMAIN** by caching resolvers
  (systemd-resolved) for the public zone's negative TTL. Flush with `resolvectl flush-caches`.

## Flux CD: what applies `k8s/` to the k3s cluster

Flux (K3S_MIGRATION.md, Phase 3.5, G1) replaces `ssh ... kubectl apply`. Three controllers in
`flux-system` (source, kustomize, helm) read the `k8s/` directory of this repository's `main`
branch on GitHub, over SSH with a **read-only deploy key**, and apply it. There is **one Flux
Kustomization per directory** under `k8s/platform/` and `k8s/apps/` (the "units", listed in
`k8s/platform/flux/units.yaml`, which `bin/flux-units` generates and `bin/k8s-lint` insists is
current) plus a root unit, `flux-system`, which is `k8s/platform/flux` applied to itself. Cilium
and k3s's own helm controller are installed outside Flux. **Git is the truth**: a change on the
cluster that is not in git is put back within ten minutes.

### First time: bring it up

Prerequisite: the work is on GitHub's `main`, not just on a local branch. Flux reads the remote.

```bash
git fetch origin && git log --oneline origin/main -1     # is the commit you expect there?
```

1. Install the controllers, their CRDs and **their network policy together**, and wait for the CRDs.
   The baseline denies every namespace that is not labelled exempt, so a controller started without
   its allow rules cannot reach the API server and crash-loops (it did, on 2026-12-11, until the
   policy was applied). Apply **server-side**, under Flux's own field-manager name: some CRDs are
   too big for the annotation a client-side apply writes, and Flux then owns the objects from the
   start.

   ```bash
   kubectl apply --server-side --force-conflicts --field-manager=kustomize-controller \
     -f k8s/platform/flux/gotk-components.yaml -f k8s/platform/flux/policy.yaml
   kubectl wait --for=condition=established --timeout=60s crd/gitrepositories.source.toolkit.fluxcd.io \
     crd/kustomizations.kustomize.toolkit.fluxcd.io
   ```

   (The deploy key in step 2 needs the `flux-system` namespace that this step creates. Until step 3
   gives the controllers a source they simply have nothing to do.)

2. Create the deploy key. This is the one Secret made by hand, because Flux has to exist before the
   Vault Secrets Operator can deliver anything. The command generates the key pair, stores it in
   the cluster and **prints the public half**:

   ```bash
   flux create secret git flux-deploy-key --namespace=flux-system \
     --url=ssh://git@github.com/falconindy/hashilab
   ```

   Add that public key on GitHub (repository, Settings, Deploy keys) with **"Allow write access"
   left UNCHECKED**. Flux must never be able to push.

3. Apply the root unit (the namespace labels, the network policy, the GitHub source, and all
   the units), then watch:

   ```bash
   kubectl apply --server-side --force-conflicts --field-manager=kustomize-controller -k k8s/platform/flux
   flux get sources git
   flux get kustomizations
   ```

   Expect `homelab` to turn Ready first, then every unit in dependency order (all 26 were Ready
   within a few minutes on 2026-12-11).

   **The first reconcile is not a no-op, and the pre-flight diff will not say so.** Flux takes
   over fields from `kubectl` and removes whatever git does not declare, so a stray
   `kubectl.kubernetes.io/restartedAt` annotation (left on a pod template by `kubectl rollout
restart`) is dropped, which changes the template and **rolls that Deployment**. On 2026-12-11
   that replaced three pods (`mqtt-explorer`, `stirling`, `static-www`) and moved the spec
   generation of twelve other Deployments without touching their pods. A second reconcile of every
   unit then changed nothing at all, so it is a one-time migration, not a steady cost. Use
   **`flux diff kustomization <unit> --path k8s/<unit>`** to predict it, not `kubectl diff`: the
   latter only sees the fields its own manager owns and reported "identical" for all of them. To
   measure what actually happened, snapshot the pods before (UIDs and restart counts) and compare:

   ```bash
   kubectl get pods -A -o json   # keep uid and restartCount per pod; compare after the reconcile
   ```

   If `homelab` does not become Ready, it is almost always the network or the key:
   `flux logs --kind=GitRepository --name=homelab`, and the CiliumNetworkPolicy in
   `k8s/platform/flux/policy.yaml` (source-controller must reach `github.com:22` by name, which
   needs the node firewall's Cilium DNS-proxy rules).

### Day to day

```bash
git push                                                  # then, within a minute, Flux sees it
flux reconcile source git homelab                         # don't wait for the poll
flux reconcile kustomization apps-teslamate               # don't wait for the ten minutes
flux get kustomizations                                   # who is Ready, who is suspended
flux diff kustomization apps-teslamate --path k8s/apps/teslamate   # what a push would change
```

- **A new app.** Add its directory, run `bin/flux-units`, commit both. A directory with no unit
  is never deployed, which is why `bin/k8s-lint` fails on a stale list. List every manifest file
  in the app's `kustomization.yaml` (lint checks that too): Flux applies only what is listed.
- **Removing an app.** Delete its directory and regenerate. Its objects are pruned, **except** its
  Namespace, PersistentVolumes and PersistentVolumeClaims, which every unit marks
  `kustomize.toolkit.fluxcd.io/prune: disabled` so that a deleted file can never take a
  namespace (and its secrets and claims) with it. Delete those by hand, on purpose.
- **A manual change on the cluster** (an emergency edit, a test) is reverted at the next
  reconcile. Suspend the unit first: `flux suspend kustomization apps-teslamate`, and resume it
  once git says the same.
- **`kubectl get helmchart` is now ambiguous.** The Flux CRDs add a second kind with that name
  (`helmcharts.source.toolkit.fluxcd.io`) beside k3s's own `helmcharts.helm.cattle.io`, which
  holds this repository's charts; name the group when it matters.
- **A Flux upgrade** is regenerating `gotk-components.yaml` (the command is at the top of
  `k8s/platform/flux/kustomization.yaml`) and a normal commit; the root unit applies it.

### A handoff from Nomad

`bin/k8s-handoff` does the Flux bracket itself. Flux would put a hand-scaled Deployment back to what
git says, so the tool **suspends the unit that owns the Deployment first** (found from the label
Flux puts on it), makes the fenced move, then **edits `replicas:` in the manifest and commits it
locally**. It **never pushes**. You push, then `resume` gives the unit back to Flux, and it
**refuses until the commit is on `origin/main` and in the revision Flux has fetched**: resuming
earlier would make Flux read the old count and stop the app. Needs `flux` on the PATH, pointed at
the cluster.

```bash
bin/k8s-handoff to-k3s <nomad-job> <namespace>/<deployment> --snapshot   # suspends, moves, commits
# ...verify the app works, flip the name if it has one...
git push                                                                  # yours to do
bin/k8s-handoff resume <namespace>/<deployment>                           # checks, then flux resume
```

`to-nomad` is the same bracket the other way (the commit sets the count back to 0). If the tool is
interrupted, the unit stays suspended (the Flux dashboard's "Units suspended" tile shows it) and
`resume` is safe to run once git matches the cluster. For a Deployment no Flux unit owns, the tool
skips the bracket and behaves as it always did. `--dry-run` shows each step, including which
manifest line it would edit, and changes nothing.

### Backing out

**Do not delete a unit, or `flux uninstall`, with pruning on**: a Kustomization that is deleted
deletes everything it applied (`deletionPolicy` defaults to `MirrorPrune`, which follows `prune`).
To stop Flux without touching the workloads: suspend the root unit and every other unit, set
each unit's `deletionPolicy` to `Orphan`, and only then remove them.

```bash
flux suspend kustomization --all -n flux-system
for k in $(kubectl -n flux-system get kustomization -o name); do
  kubectl -n flux-system patch $k --type merge -p '{"spec":{"deletionPolicy":"Orphan"}}'
done
flux uninstall --keep-namespace --dry-run    # read what it would delete before running it for real
```

This back-out has **not been rehearsed**. Rehearse it on one throwaway unit before relying on it.
