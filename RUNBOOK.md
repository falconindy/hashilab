# RUNBOOK

Break-glass and incident procedures for the homelab. Keep this readable without
a working cluster — during an incident the fancy tooling may be what's broken.

## Regenerate an OpenBao root token

OpenBao (the secrets store and SSH CA) auto-unseals from a **static key sealed to each node's TPM**
(`seal "static"`, `roles/openbao`), with **one Shamir recovery key** (threshold 1 of 1). The root
token is normally revoked; this ceremony reconstructs one on demand. It is authorized by the
**recovery key**, not the unseal key, and runs **unauthenticated**: that is the point of break-glass.

Prerequisite: the recovery key, retrievable offline (it was printed once at `bao operator init`;
the same init output holds the original root token). If it is lost, root is unrecoverable. Because
unseal is automatic you never otherwise touch it, so periodically confirm it still exists.

```bash
export BAO_ADDR=https://vault.i.falconindy.com:8200

# 1. Start the ceremony. Note the printed Nonce and OTP.
bao operator generate-root -init

# 2. Submit the recovery key against that nonce. The submission prints an "Encoded Token".
bao operator generate-root -nonce=<nonce>   # paste the recovery key when prompted

# 3. Decode the encoded token with the OTP from step 1 to get the real token.
bao operator generate-root -decode=<encoded-token> -otp=<otp>
```

When done with whatever required root, **revoke it again**: root tokens have no TTL, and a
forgotten one is the liability this setup exists to avoid:

```bash
bao token revoke <token>
```

Useful around the edges:

- `bao operator generate-root -status` — inspect an in-progress ceremony.
- `bao operator generate-root -cancel` — abort. Always cancel a botched attempt before re-running
  `-init`; a stale ceremony rejects a fresh start.

Day-to-day admin access does not use root: `bao login -method=oidc` through Pocket-ID, with the
`admin` policy (`tofu/policies/vault/admin.hcl`). There is deliberately no `userpass` login.

**The unseal key.** Each node holds the same 32-byte key, sealed to its own TPM in
`/etc/openbao/unseal.cred` (PCR 7). The plain key is kept offline only, as the base64 file the
`openbao` role takes. To replace or rebuild a node, run the role with
`-e openbao_unseal_key_file=<that file>` (it seals the key to the new TPM); the node then joins
and unseals itself. Without that key a rebuilt cluster cannot read a snapshot.

## Bootstrap or grow the k3s cluster

k3s runs on the `k3s_servers` hosts (embedded etcd, Cilium as the CNI). The `k3s` role installs and
configures it and **enables but never starts** it: the first server has to come up before the others
can join, and a running server is only restarted by hand, one at a time, so etcd keeps quorum
(`bin/k3s-restart` does that for the servers already running; a new one is started by hand, below).

```bash
# 1. Once: the shared join token. Every server reads it from here.
bao kv put kv/k3s/token token="$(openssl rand -hex 32)"

# 2. Converge the host(s). Firewall first, so the new ports are open before k3s
#    tries to use them.
ansible-playbook site.yml -i inventory/hosts.yml --tags firewall,k3s -l nomad0.m.falconindy.com

# 3. Start the FIRST server (k3s_init_host: first host under k3s_servers).
ssh nomad0.m.falconindy.com systemctl start k3s

# 4. GATE: the node is NotReady until Cilium is up (it installs itself from the
#    HelmChart manifest the role dropped in /var/lib/rancher/k3s/server/manifests).
ssh nomad0.m.falconindy.com kubectl get nodes
ssh nomad0.m.falconindy.com kubectl -n kube-system get pods

# 5. Growing to three servers: uncomment nomad1/nomad2 under k3s_servers in
#    inventory/hosts.yml, converge them, and start k3s on each ONE AT A TIME,
#    waiting for `kubectl get nodes` to show it Ready before the next.
```

`k3s_cluster_cidr`/`k3s_service_cidr` (`inventory/group_vars/k3s_servers.yml`)
are fixed once the first server has started; changing them means rebuilding.

## Restore k3s from an etcd snapshot

For a lost or corrupted cluster datastore. A restore is disruptive and rewinds **all** cluster state
to the snapshot's moment, so use it only when the cluster cannot be repaired in place. Anything else
on the same hosts is unaffected and must keep running.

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
- The server join token: `bao kv get -field=token kv/k3s/token`. Snapshots hold
  the cluster CA keys, encrypted with a key derived from this token, so a snapshot
  alone is not enough to read the secrets and a restore onto a _different_ host
  needs the token. It is deliberately not stored next to the copies.

**What is lost.** Anything created after the snapshot, including objects applied
since and Secrets made by hand (for example the dark-launch certificate). The
manifests in `k8s/` are the source of truth: re-apply them afterwards.

**Steps (three servers; S1 is the one you restore on, S2 and S3 the others).**

1. Stop k3s on **all** servers with `systemctl stop k3s`. The unit uses `KillMode=process`, so
   this leaves the pods running. This role does not install `k3s-killall.sh` (the upstream installer
   creates it), so stop the remaining k3s container processes yourself, and **only those**: k3s's
   container shims run from `/var/lib/rancher/k3s/data/<hash>/bin/`, while Docker's run from
   `/usr/bin` and must not be touched, so never kill shims by name.

   ```bash
   killtree() { local p; for p in "$@"; do killtree $(pgrep -P "$p"); kill -9 "$p" 2>/dev/null; done; }
   killtree $(pgrep -f '/var/lib/rancher/k3s/data/[^/]*/bin/containerd-shim')
   ps -eo args | grep -c '[k]3s/data/.*containerd-shim'   # expect 0
   ```

   **Rehearsed 2026-12-08, passed, on one node (nomad1) of three**, with Docker's containers
   running. `systemctl stop k3s` left all 9 k3s shims (and their pods) running, as
   `KillMode=process` says it will; the snippet above then took the shim count to 0; the 60 Docker
   containers kept the same IDs throughout. The `containerd` you will still see after the stop is
   **Docker's** (`/usr/bin/containerd`, started at boot), not k3s's own, which exits with k3s, so
   there is nothing more of k3s to kill, and never kill containerd by name. After
   `systemctl start k3s` the node was Ready in about 10 seconds and every pod on it was running
   again within about two minutes (a few showed `Unknown` for the first moments). What was NOT
   rehearsed: doing this on all three nodes at once, which is what a restore needs, because that
   stops the whole cluster; the quorum-safe single-node version above is the part that carried the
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

## OpenBao raft snapshots: where they are, and restoring one

**Where they are.** A nightly snapshot at 03:27 (New York time) is written to
`/clusterdata/openbao-snapshots/openbao-<timestamp>.snap`, mode 600, kept 30 days. It is taken by
the `openbao-snapshot` CronJob on k3s (`k8s/platform/openbao-snapshot/openbao-snapshot.yaml`). The
job unpacks each snapshot and checks the SHA256SUMS inside it before keeping it, and refuses to
write unless the destination is the NFS share. **Filename times are UTC**. The 30-day prune uses
file modification time. The last snapshot of the old Vault (retired 2026-12) is
`/clusterdata/vault-snapshots/vault-20261223T144142.snap`; nothing prunes it any more.

**Is it alive?** The `K3sOpenBaoSnapshotStale` alert fires if there has been no successful run in 26
hours. By hand: `kubectl -n openbao-snapshot get cronjob,jobs`, and read the log of the latest job.
To take one now, outside the schedule:

```bash
kubectl -n openbao-snapshot create job --from=cronjob/openbao-snapshot manual-$(date +%s)
```

**Check a file** without touching any cluster (OpenBao has no `snapshot inspect`): it is a
gzipped tar holding `state.bin`, `meta.json` and `SHA256SUMS`.

```bash
d=$(mktemp -d) && tar -xzf <file> -C "$d" && (cd "$d" && sha256sum -c SHA256SUMS)
```

**Restore.** **Rehearsed 2026-12-23, passed**, into a throwaway single-node OpenBao with the same
unseal key: the restored cluster accepted a real admin token and returned the same secrets. A
restore replaces the whole OpenBao state, so on the live cluster read `bao operator raft snapshot
restore -h` first. In outline: on the active node of a running, unsealed cluster,
`bao operator raft snapshot restore <file>` rewinds OpenBao to the snapshot's moment (everything
written since is lost). Onto a **rebuilt** cluster, the nodes must use the **same static unseal
key** (see "The unseal key" above), because the snapshot is protected by the barrier key that key
unseals; add `-force` if the cluster was initialised separately. Keep the unseal key somewhere that
does not depend on OpenBao itself. Nothing but a restore from a snapshot can bring back the
OpenBao-only state (the SSH CA, KV secrets), which is why this is the one backup that is checked by
an alert.

## NAS snapshots of the `clusterdata` share

Every stateful service's data lives on the share, so a Btrfs snapshot of it is the
restore point for a bad migration step, a corrupted data directory or a deleted file.
Two kinds, in one hidden directory on the NAS (`/volume1/.clusterdata-snapshots`, not
exported over NFS):

- **Before a migration:** `bin/nas-snapshot create pre-<app>`. These are never deleted
  automatically.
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

**Restore one service's data from a snapshot.** Nothing restores automatically. Stop the service
(suspend its Flux unit and scale its Deployment to 0), then on the NAS copy its directory out of the
snapshot over the live one (snapshots are read-only and at
`/volume1/.clusterdata-snapshots/<name>/<service>/`), and start it again.

## The `*.i.falconindy.com` front door

App names move to `<service>.i.falconindy.com`. The k3s Traefik is the front door for all of them;
infrastructure is named under `m.falconindy.com` (the machines) and `vault.i.falconindy.com`. The
old `<service>.service.home` names no longer resolve.

**How a request flows.** A static wildcard (the `i.falconindy.com` zone block in the nodes' resolver,
`os/etc/coredns/Corefile.j2` from `roles/coredns`, and the same in
`k8s/platform/coredns-custom`) answers every one-label name with the MetalLB address
`10.0.100.200`. The k3s Traefik serves the public Let's Encrypt wildcard, and the service's own
`k8s/apps/<name>/route.yaml` points at the pod (or, for the NAS, at its address).

**Adding a service.** Give it a `k8s/apps/<name>/route.yaml` with the pod as backend. The name
needs no DNS change: the wildcard already answers it.

**The dashboard is at the apex (2026-12-10).** `https://i.falconindy.com` itself serves the homelab
dashboard, which is why that name, not just the one-label wildcard, is in the certificate and
answered by the static DNS. It has no other name: `d.service.home` no longer resolves (its DNS flip,
`dns/flip/d`, is deleted) and `d.i.falconindy.com` is not served. To serve the dashboard on a
different name, change all three places together: its route, the certificate's `dnsNames`, the static
DNS in `os/etc/coredns/Corefile.j2` and `coredns-custom`.

**The certificate.** cert-manager issues one `*.i.falconindy.com` certificate from production
Let's Encrypt (DNS-01 through Cloudflare) into the Secret `traefik/i-falconindy-wildcard`; both
Traefik replicas serve it from the TLSStore and reload on renewal without a restart. The
Cloudflare token lives only in OpenBao, at `kv/k8s/cloudflare` (field `token`, zone-scoped, Zone
-> DNS -> Edit), delivered by the Vault Secrets Operator. To rotate it, write a new version
there; the Secret follows within the hour. There is deliberately no ACME contact email.

**Things that behave differently on the new names**

- **Radarr and Sonarr ask for a login.** Their `DisabledForLocalAddresses` setting treats a
  request as local only when `X-Forwarded-For` has a single entry. Traefik trusts the forwarding hop
  (so backends see the real client), which makes the header two entries (client, then the hop), and
  they then require their normal login. Decided 2026-12-09: keep the trusted forwarding. The old
  names are unchanged.
- **Home Assistant needs `trusted_proxies`.** Before it moves behind the front door, its
  `http: trusted_proxies` must include the k3s nodes (`10.0.100.100-102`) and the pod CIDR
  (`10.42.0.0/16`), or it will report a node as the client and trusted networks and `ip_ban`
  will key on the wrong address. Home Assistant, its MCP server and maramon are the last to move.

**Where the names do and do not resolve**

- **Resolve:** LAN clients (DHCP hands out the nodes' CoreDNS, `10.0.100.100` to `.102`), k3s
  pods, and every host's own processes (a static `/etc/resolv.conf` listing the nodes' CoreDNS;
  the bastion lists the three nodes and `1.1.1.1`).
- **Devices that bypass the LAN resolver** (Android Private DNS pinned to a provider, browser
  secure DNS) cannot resolve the names, and a real domain leaks such lookups to a public
  resolver. Away from home, add a Tailscale split-DNS entry for `i.falconindy.com` pointing at
  `10.0.100.100` and `10.0.100.101` (admin console > DNS > Add nameserver > Custom, restricted
  to the domain).
- **A name looked up before the wildcard existed is cached as NXDOMAIN** by caching resolvers
  (systemd-resolved) for the public zone's negative TTL. Flush with `resolvectl flush-caches`.

## Flux CD: what applies `k8s/` to the k3s cluster

Flux replaces `ssh ... kubectl apply`. Three controllers in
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
     --url=ssh://git@github.com/falconindy/homelab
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
  Namespace, PersistentVolumes and PersistentVolumeClaims, which each carry
  `kustomize.toolkit.fluxcd.io/prune: disabled` in their own manifest (`bin/k8s-lint` fails on one
  that does not) so that a deleted file can never take a namespace (and its secrets and claims)
  with it. Delete those by hand, on purpose.
- **A manual change on the cluster** (an emergency edit, a test) is reverted at the next
  reconcile. Suspend the unit first: `flux suspend kustomization apps-teslamate`, and resume it
  once git says the same.
- **`kubectl get helmchart` is now ambiguous.** The Flux CRDs add a second kind with that name
  (`helmcharts.source.toolkit.fluxcd.io`) beside k3s's own `helmcharts.helm.cattle.io`, which
  holds this repository's charts; name the group when it matters.
- **A Flux upgrade** is regenerating `gotk-components.yaml` (the command is at the top of
  `k8s/platform/flux/kustomization.yaml`) and a normal commit; the root unit applies it.
  Regenerating drops the digest pins Renovate put on Flux's images, so the new controllers run by
  tag until Renovate's next "Pin dependencies" PR. That is allowed: `flux-system` is exempt from
  the image policy (below), so Flux can always start.

### Pods refused for an unpinned image

The `images-pinned-by-digest` policy (`k8s/platform/image-policy`) refuses to create a pod, in any
namespace but `kube-system` and `flux-system`, whose image is not `name:tag@sha256:<digest>`. The
error names the images: `image not pinned by digest: nginx:1.31`. Running pods are never touched,
but a pod that is evicted, rescheduled or rolled is created again and must pass.

- **The usual cause** is an image that bypassed the checks: a `kubectl run` or `kubectl debug` with
  a tag (pin it: `docker buildx imagetools inspect <image>` prints the digest), or a chart release
  that added an image (`bin/helm-image-check` names it; pin its tag in the chart's values under a
  `# renovate:` comment).
- **To let pods through now** (a pod that must run and cannot wait for a fix): delete the binding,
  `kubectl delete validatingadmissionpolicybinding images-pinned-by-digest`, and keep Flux from
  restoring it while you fix the image, `flux suspend kustomization platform-image-policy`.
  `flux resume` it afterwards.
- **To go back to audit only**, set the binding's `validationActions` to `[Warn, Audit]` in git.

### Converting a HelmChart to a HelmRelease

**Deleting a k3s `HelmChart` uninstalls its release, and nothing here stops that.** Removing the
controller's finalizer (`wrangler.cattle.io/on-helm-chart-remove`) first does not prevent it: tried on
MetalLB (2026-12-23), whose pods, nine CRDs, `IPAddressPool` and `L2Advertisement` were gone within
seconds, and the ingress VIPs with them. A conversion is therefore an uninstall, then a fresh
install by Flux, and when the change is merged Flux's prune of the old `HelmChart` is what starts it.
Always spell the group out (`helmcharts.helm.cattle.io`): plain `helmchart` may mean Flux's.

Headlamp was converted this way (`k8s/platform/headlamp/helmrelease.yaml`) and was back within about
a minute: the Deployment was recreated, Flux reported the release as `upgrade succeeded`, and nothing
needed repair.

**Convert a chart only if** it can be down for a minute or two, and uninstalling it removes nothing
that Flux will not put back. **Leave it on `HelmChart`** if it:

- ships its CRDs as templates (not in the chart's `crds/` directory): the uninstall deletes the CRDs and
  every custom resource of those kinds. MetalLB does (`charts/crds/templates/`); check a chart's
  tarball before converting it.
- carries live traffic or the cluster's own plumbing (MetalLB, the internal Traefik, Cilium), where
  an outage during the swap is not acceptable.

If a conversion goes wrong, recreate the `HelmChart` from git (`git show <commit>:k8s/platform/<x>/helmchart.yaml
| kubectl apply -f -`), and re-apply whatever custom resources the uninstall removed.

To convert a chart that qualifies:

1. **Allow its hosts first.** source-controller can reach only the hosts its policy names
   (`k8s/platform/flux/policy.yaml`). Add the chart repository's index host (the tarball is usually a
   GitHub release asset, already allowed), merge and push that, then
   `flux reconcile kustomization flux-system --with-source`.
2. **Merge and push the conversion** (the `HelmChart` file is replaced by `helmrelease.yaml`), then
   `flux reconcile kustomization flux-system --with-source` and
   `flux reconcile kustomization <unit>`.
3. **Watch it:**
   ```bash
   flux get helmrelease -n flux-system <name>
   kubectl -n <namespace> get pods
   ```
   If the first install fails while k3s's uninstall is still removing objects, the HelmRelease retries
   (`install.remediation.retries`); `flux reconcile helmrelease -n flux-system <name>` hurries it.
4. **To back out,** revert the commit: the `HelmChart` returns and k3s installs the chart again.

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
