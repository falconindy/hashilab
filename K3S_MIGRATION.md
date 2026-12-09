# Nomad to k3s migration plan

Status: **draft, 2026-12-06.** k3s is running as three servers with a dark-launch internal Traefik and `static-www` (see `k8s/`). Nothing real has moved yet.

## 1. Goals and rules

- Migrate **gradually, in small cliques**. A clique may have a scheduled outage; the whole homelab never does.
- **Home Assistant and maramon must always be available** (the family relies on them). See [section 6](#6-the-two-services-that-must-stay-up-home-assistant-and-maramon) for what that can and cannot mean.
- **Stop anywhere.** Every phase ends with a fully working hybrid, so there is no deadline. The intended end state is **Nomad retired** (decision 5), but nothing forces the pace: Nomad and k3s can coexist for as long as you like.
- **Redundancy mirrors Nomad.** Replica counts and rollout behavior on k3s follow the current job. Only the internal `traefik` job declares redundancy today (`count = 2`).
- **Vault stays. Consul's future is deliberately undecided** (see [section 11](#11-after-the-migration)). The plan avoids creating _new_ hard dependencies on Consul beyond catalog sync and the KV flip list, so retiring it later stays possible.
- **Never modify the Nomad HA or maramon jobs before their own cutover.** Everything before that point is additive.

## 2. What the repo says (the facts this plan rests on)

### Dependency graph

Taken from the Consul intentions in `tofu/modules/consul/mesh/main.tf`, the authoritative "who talks to whom":

| Destination                             | Callers                                                  |
| --------------------------------------- | -------------------------------------------------------- |
| `mosquitto`                             | homeassistant, maramon, mqtt-explorer, rtl433, teslamate |
| `postgres`                              | grafana, homeassistant, pocket-id, teslamate             |
| `go2rtc`                                | homeassistant, maramon                                   |
| `zwave-ws`                              | homeassistant                                            |
| `nut`                                   | homeassistant                                            |
| `deluge`                                | radarr, sonarr                                           |
| `jackett`                               | radarr, sonarr                                           |
| `jellyfin`                              | radarr, sonarr                                           |
| `prometheus`                            | grafana                                                  |
| `victorialogs`                          | grafana, vector                                          |
| `homeassistant`                         | homeassistant-mcp, traefik-ingress                       |
| `pocket-id`, `immich`, `deluge-inbound` | traefik-ingress                                          |
| everything (`*`)                        | prometheus (scrapes), traefik (ingress)                  |

Three **hubs** (`mosquitto`, `postgres`, `go2rtc`) connect most of the homelab into one component, so you cannot cut cliques along the arrows. The plan handles this with a bridge ([section 3](#3-the-coexistence-architecture)) and by moving things **outside-in**: leaves first, hubs last.

### Hardware pins

All three servers are Intel N100s with Quicksync (`/dev/dri`), so GPU jobs (`go2rtc`, `immich`, `jellyfin`) can run anywhere. Three USB devices pin services to specific nodes, with no failover today and none after:

| Node   | Pinned hardware       | Service    |
| ------ | --------------------- | ---------- |
| nomad0 | RTL-SDR radio         | `rtl433`   |
| nomad1 | Zooz Z-Wave 800 stick | `zwave-js` |
| nomad2 | APC UPS (USB)         | `nut`      |

### Who is exposed to the internet

Through the external Traefik (`traefik-ingress`): `homeassistant`, `immich`, `pocket-id`, and `deluge` (TCP 52520). The path is **router port-forward to the keepalived VIP `10.0.100.109`, port 8443**. keepalived's health check hits `127.0.0.1:8443/ping` on whichever host holds the VIP, so the VIP only lands where a `traefik-ingress` instance is running. That coupling must be redesigned when external ingress moves ([P8](#phase-8-edge-and-infrastructure)).

### Operational dependencies that are easy to miss

- **`pocket-id` is the OIDC provider for Vault and Nomad login**, so `bin/vault-ssh-agent` (and therefore every Ansible run) depends on it. If it is down, you cannot mint an SSH cert. Mint one right before moving it.
- **`docker-registry` serves private images** such as `maramon:latest` (`force_pull`) and the Docker Hub pull-through cache. k3s must be able to pull from it (a `registries.yaml` entry), and it should be among the last things to move.
- **Vault identities.** Nomad jobs use a default templated role (`nomad-workloads`, secrets under `kv/data/default/<job>`) plus a few named roles (`traefik`, `docker-registry`, `raft-snapshotter`). k3s should mirror this with Vault Kubernetes auth, templated on the service-account name, so **existing KV paths work unchanged**.
- **Consul-coupled consumers:** Prometheus (Consul service discovery), the homelab dashboard (polls the Consul catalog), Traefik on Nomad (Consul catalog provider), and CoreDNS (`rewrite` lines generated from Consul tags).
- **Nomad-only constructs:** `raw_exec` jobs (`weekly-maintenance`, `cluster-config-snapshotter`), `exec2` init-style tasks in `sonarr`/`radarr`, three `system` jobs (`coredns`, `vector`, `node-exporter`), and five host-network jobs.
- **Bastion is outside the lab VLAN on purpose.** `bastion` (a Raspberry Pi 5, aarch64, `10.0.1.99`) is the only machine in the `dc2` datacenter, kept separate to segregate ARM from x86 and to keep everything except `omada-controller` out of the main-LAN VLAN. Only the three `*` infrastructure jobs (`node-exporter`, `vector`, `weekly-maintenance`) also run there, which is intended (node-level infrastructure, not applications). The plan keeps that boundary: bastion does **not** join k3s (decision 9).
- **Stateful singletons on the NFS share** (one writer only): `homeassistant`, `postgres`, `mosquitto`, `zwave-js`, `immich` (and its own db), `pocket-id`, `prometheus`, `victorialogs`, `grafana`.

## 3. The coexistence architecture

Three mechanisms make gradual migration possible. Build them in Phase 0, before moving anything.

```mermaid
flowchart LR
  clients["LAN clients"] --> dns["CoreDNS (Nomad)<br/>per-name flip list"]
  dns -->|"name not flipped"| tn["Traefik (Nomad)"]
  dns -->|"name flipped"| tk["Traefik (k3s)"]
  tn --> nomad["Nomad services<br/>(Connect mesh)"]
  tk --> k3s["k3s services"]
  k3s -->|"TLS, via forwarder sidecar"| bridge["hub-bridge job (Nomad)"]
  bridge -->|"Connect mTLS"| hubs["mosquitto, postgres, go2rtc<br/>(still on Nomad)"]
```

### 3.1 Per-name DNS flip (ingress and rollback in one move)

Both Traefik instances can serve the same hostname. A name is "flipped" by pointing it at the k3s Traefik instead of the Nomad one. The CoreDNS template that generates `rewrite name exact <svc>.service.home traefik.service.home` can read a **flip list from Consul KV** and rewrite those names to the k3s address. Flipping is `consul kv put`; rolling back is `consul kv delete`. CoreDNS already reloads on change (`SIGUSR1`), so there is no job redeploy. A mistaken flip is undone in seconds.

### 3.2 The hub bridge (decouples the three hubs without touching consumers)

The central problem: a pod on k3s cannot use Nomad's mesh, and Nomad consumers cannot reach a hub that has moved to k3s.

The solution is a **new, additive Nomad job `hub-bridge`**. It is a plain Connect _consumer_ of `mosquitto`, `postgres` and `go2rtc` (allowed by new intentions in tofu), and it listens on LAN host ports with a Vault-issued TLS certificate. Nothing about the hubs or their existing consumers changes, so it is risk-free for Home Assistant and maramon. k3s pods reach the hubs through it:

- **Forwarder sidecar.** A small TCP proxy container in the pod listens on the same loopback ports the app already uses (`1883`, `5432`, …) and speaks TLS to the bridge. Apps keep their config unchanged. That includes Home Assistant, which today reaches everything on `localhost:<port>` through mesh upstreams.
- **Direction.** Because hubs move _last_, the bridge is only ever needed in one direction (k3s consumer, Nomad hub). The reverse (Nomad consumer, k3s hub) never occurs, because every consumer has moved by the time its hub does.
- **Allow-list (inside HAProxy, not the host firewall).** A bridge-mode job's published ports are DNAT'd and go through the forward hook, which the nftables role does not filter, so the bridge enforces its own allow-list: the k3s pod CIDR plus the three k3s node addresses. Both are needed, and this was measured, not assumed: a pod on the same node as a bridge instance arrives with its pod address, while a pod on another node is masqueraded to its own node's address as it leaves.
- **Redundancy.** After HA and maramon move they depend on the bridge until the hubs follow, so run it with two instances. This is a Nomad-side transitional job, not a k3s workload, so it does not conflict with the "mirror Nomad" rule. Settled in decision 2.

A rejected alternative, joining k3s to the Consul mesh with `consul-k8s`, is described in [section 9](#9-alternatives-considered).

### 3.3 Single-writer handoff for stateful services

Many services keep state on the NFS share where **two writers corrupt data** (especially `postgres`, `mosquitto`, `homeassistant`). Every stateful move follows one fenced protocol, ideally as a script (`bin/k8s-handoff`):

1. Take a Btrfs snapshot of the `clusterdata` subvolume on the NAS (see [section 8](#8-verification-results)) and an application-level backup.
2. `nomad job stop <job>` (**not** `-purge`; the job stays registered for rollback).
3. Verify no allocation is running and the data directory has no open handles.
4. Only then scale the k3s Deployment from 0 to 1. The Deployment is committed with `replicas: 0` until this step.
5. Health-check, flip the DNS name, soak.

## 4. How every clique moves

1. **Prepare (no impact).** Manifests in `k8s/apps/<app>/`; a Vault role and policy via tofu; Cilium network policies mirroring the intentions; scrape, log and alert parity confirmed; a rollback card written.
2. **Shadow where possible.** Stateless parts run on k3s alongside Nomad before the window (a flip decides who serves).
3. **Window.** Announce; run the handoff protocol for stateful pieces; flip names; smoke tests.
4. **Soak** until you are satisfied (alerts quiet, nothing odd in the logs). Rollback is still `nomad job run` plus un-flip.
5. **Retire.** Purge the Nomad job, remove its intentions from tofu, archive the job file.

**Rollback** is always the same shape: un-flip the name, stop the k3s pod, `nomad job run` the old job, and restore the NFS snapshot only if the data was damaged.

## 5. The phases

Effort is relative (S/M/L), not calendar time. Each phase has an **exit gate**: the previous phase has soaked with quiet alerts, and the rollback card for it has been exercised at least once.

### Phase 0: Platform and bridge (L; nothing moves)

Everything is additive. No service changes.

| #    | Work                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| ---- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0.1  | **Real certificate on k3s Traefik. DONE** (`k8s/platform/traefik-internal/certificate.yaml`, `tls.yaml`). The `*.service.home` wildcard comes from Vault `pki_int` (the same `traefik` role the Nomad Traefik uses, 100-day lifetime, renewed 10 days early) through a Vault Secrets Operator `VaultPKISecret`, authenticated by a tofu role (`k8s-traefik-certs`) pinned to one ServiceAccount whose policy allows only that issue path. Verified through `10.0.100.200` with full verification against the home CA, then the dark-launch cert was deleted. cert-manager is kept for the public ACME wildcard in 0.13 (the `i.falconindy.com` path would replace this with DNS-01).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| 0.2  | **Vault identity for pods.** Kubernetes auth with a templated default policy (service-account name maps to `kv/data/default/<name>`), mirroring `nomad-workloads`. Secrets delivered by Vault Secrets Operator.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| 0.3  | **Ingress address (decision 6). DONE** (`k8s/platform/metallb/`). A MetalLB L2 address for the k3s Traefik, `10.0.100.200`, from the pool `10.0.100.200-209` (outside the DHCP window, checked free). Needed because Nomad's Traefik already binds host ports 80 and 443 on two nodes, so the k3s one can't use them during the hybrid. Verified: the page is served through the router, Traefik logs the client's real address (so the `internal-only` allow-list works), and deleting the Traefik pod on the announcing node moved the address to a node with a ready pod, with 0.6 s of failed probes. Needs a firewall rule for MetalLB's memberlist port (7946) between the servers. External ingress keeps its keepalived VIP until Phase 8.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| 0.4  | **DNS flip mechanism. DONE** (`jobs/coredns.hcl`, tofu `coredns` Consul role) **and a `coredns-custom` stanza so pods resolve `home` and `consul` names.** To flip a name to the k3s Traefik: `consul kv put dns/flip/<name> "<why>"` (`bin/supercow` for the management token); to undo it: `consul kv delete dns/flip/<name>`. CoreDNS reloads on its own and the answer (`10.0.100.200`) carries a 10-second TTL. Tested in a lab first (flip, undo, a k3s-only name, AAAA/HTTPS answered "no data", malformed keys ignored) and live with a throwaway name on all three resolvers. Keys must be valid lowercase hostname labels; anything else is silently ignored. Only flip a name once its `IngressRoute` exists on k3s, since the k3s Traefik serves only names it has routes for.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| 0.5  | **`hub-bridge` job. DONE** (`jobs/hub-bridge.hcl`, `k8s/platform/hub-bridge/`, grants in tofu). Two instances (HAProxy 3.5.0) on `hub-bridge.service.home`: mosquitto 18883, postgres 15432, go2rtc 11984, certificate from `pki_int`, with an allow-list inside HAProxy instead of firewall rules (see 3.2). The pod-side forwarder (`k8s/platform/hub-bridge/forwarder.cfg` as a kustomize base plus a sidecar snippet; usage in `k8s/README.md`) listens on the loopback ports the app already uses and verifies the bridge's certificate. Proven with a throwaway pod (since deleted) from a pod on a different node and one on the same node as an instance: MQTT answers "not authorised" to a no-credentials connect (the real broker, not anonymous), `pg_isready` reports accepting connections, go2rtc returns 200, and the bridge's own log shows the source addresses. Lab-tested first (data path, allow-list, certificate verification, failover) which caught two HAProxy 3.5 config errors. Not covered yet: client certificates (mTLS) per consumer, since the hubs authenticate themselves; revisit with 0.11 network policy.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| 0.6  | **Observability parity. DONE** (`k8s/platform/observability/`, `jobs/monitoring.hcl`). The Prometheus that stays on Nomad until Phase 4 discovers k3s through the Kubernetes API (all three API servers listed per job, since there is no VIP) with a read-only ServiceAccount token held in Vault KV, and scrapes 34 targets: API servers, kubelets, cAdvisor, etcd, Cilium, CoreDNS, Traefik, cert-manager, MetalLB, the Vault Secrets Operator, kube-state-metrics and Vector. A Vector DaemonSet ships pod logs to VictoriaLogs through the Nomad Traefik in the Nomad schema (the Nomad Vector keeps running). A `k3s` alert group covers etcd (leader, flapping, disk sync, quota), nodes, workloads, Cilium, client certificates and the k3s Traefik wildcard. Needed along the way: etcd's metrics listener, firewall rules for the Nomad bridge, and the pod CIDR on the Nomad Traefik's `internal-only` allow-list (Cilium does not masquerade a pod's traffic to another cluster node, so pods reach Nomad services with their own address; the Nomad `traefik-ingress` allow-list is untouched). Not yet covered: etcd snapshot freshness (0.9) and Grafana dashboards for k3s.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| 0.7  | **Storage conventions.** NFS PersistentVolume pattern, ownership and `fsGroup`, and the handoff script (3.3). Decide how device nodes are exposed (`/dev/dri`, USB serial): a generic device plugin versus privileged hostPath.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| 0.8  | **Registry access.** A `registries.yaml` entry and pull behavior for `docker-registry.service.home:5000` (private images, `force_pull` semantics).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| 0.9  | **Backups and restore. PARTLY DONE.** Done: the scheduled off-node copies appear (timers active, twice-daily snapshots per node on the share, checked 2026-12-07), and the restore was **rehearsed for real** with `bin/k3s-restore-rehearsal`: a share copy restored into a throwaway k3s on the laptop with the Vault token, the restored API server came up with the Node objects, the encryption config came back, a restored Secret matched the live one by hash, and the only differences from live were objects created after the snapshot. A made-up token is refused. Found and recorded in `RUNBOOK.md`: the token must be `K3S_TOKEN` (`--token-file` is ignored on restore) and k3s exits 0 even when the restore failed, so judge by the log. **The Vault raft snapshot now runs on k3s** (`k8s/platform/vault-snapshot/vault-snapshot.yaml`, tofu role `k8s-raft-snapshotter` with a policy that allows only the snapshot read): a manual run on 2026-12-07 logged in, saved and verified a snapshot (`root:root`, mode 600, passes `vault operator raft snapshot inspect`), pruned by the 30-day rule, and ran under the default-deny baseline with a single allowed flow. The first scheduled run (03:12 on 2026-12-08) completed and wrote a verified snapshot, so the Nomad job's `vault` group was removed (with its policy grant). **Also written, awaiting deploy:** a freshness alert for the etcd snapshot copies (`K3sEtcdSnapshotCopyStale`, fed by a node-exporter textfile; needs `jobs/node-exporter.hcl` and `jobs/monitoring.hcl` deployed), and a recurring NAS snapshot script (`roles/synology/files/clusterdata-snapshot`, installed and tested on the NAS; it still needs its DSM Task Scheduler task created by hand, see `RUNBOOK.md`). **Still to do:** a Consul snapshot home that does not depend on Nomad (decided: a k3s CronJob, built next). The runbook's stop-and-kill step (step 1) was rehearsed on one real node on 2026-12-08: it stopped k3s, took the shim count to 0 and left all 60 Docker containers untouched. |
| 0.10 | **Operator access.** A kubeconfig for your laptop (with a `tls-san` name), RBAC, and a `bin/k8s-apply` wrapper to replace the `ssh ... kubectl` pipe.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| 0.11 | **Network policy baseline. DONE** (`k8s/platform/network-policy/baseline.yaml`, `bin/k8s-netpol-check`, patterns in `k8s/README.md`). One cluster-wide Cilium policy denies everything except DNS for any namespace labelled `lab.home/network-policy: baseline`; each app states its own allows in a `CiliumNetworkPolicy` beside its manifests (the Cilium equivalent of an intention). Opt-in by label, so the platform namespaces are untouched (a deliberate choice; revisit them one at a time). `static-www` is the first user: reachable only from Traefik, no outbound at all, still serving through the VIP. `bin/k8s-netpol-check` proves it from real pods (24 checks) and is the regression test for Cilium upgrades. Two behaviours found by testing, not assumed: a Nomad container (Prometheus, the hub bridge) is Cilium's `world`, so scrape allows must say so; and a node address is `host` or `remote-node`, not a CIDR. The hub-bridge base ships its own egress policy. Not covered: per-consumer client certificates on the bridge (the policy now narrows who may reach it, which was the reason to defer them).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| 0.12 | **Consul catalog sync (decision 4). DONE** (`k8s/platform/consul-sync/consul-sync.yaml`, usage in `k8s/README.md`). Runs `consul-k8s-control-plane sync-catalog` 2.1.1 (sync only: no mesh, no sidecars, nothing copied into Kubernetes), opt-in per Service by annotation, with the Consul token from tofu delivered by the Vault Secrets Operator. **Deliberately not the Helm chart:** the chart's post-install hook `feature-gate-set` writes feature-gate intent to the production Consul servers on every install and upgrade, and it renders whenever the chart is pointed at external servers, so a plain Deployment of the same binary is used instead. Measured with a throwaway Service: it registers under the plain name, per pod, with the annotation tags carried over; **its health check follows real pod readiness** (up to ~30 s lag each way); a stopped or deleted app is removed within ~25 s, never left green. Side effects to know: the `traefik.enable` tag makes CoreDNS send the name to the Nomad Traefik (which ignores non-Connect services, so a 404) until the name is flipped, and two registrations of one name merge, so the handoff must stop the Nomad job first. Found by running it: Consul's datacenter is `global` (not `dc1`), the sync needs TLS gRPC port 8503 besides the API, and the nodes' firewall needed the k3s node set for 8503. Prometheus needs no sync (k3s is scraped through the Kubernetes API, 0.6).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| 0.13 | **Front door for `i.falconindy.com` (only if 11.3 is done first).** cert-manager with ACME DNS-01 (the Cloudflare token delivered by the Vault Secrets Operator), the wildcard pointing at the MetalLB address, a pass-through `IngressRoute` per Nomad-hosted service, the Nomad Traefik's default rule extended to accept both names, and the k3s nodes added to its `forwardedHeaders` trusted IPs.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |

**Exit gate:** a throwaway pod can reach each hub through the bridge, a real certificate serves `d.service.home` from k3s, and a Vault-authenticated pod reads its KV secret.

### Phase 1: Web leaves (S)

`static-www` (done in dark launch), `stirling`, `thelounge`. No dependencies other than ingress; persistent state is a single NFS directory each. This phase exists to **prove the machinery** (certificate, DNS flip, NFS volume, Vault auth, rollback) on services nobody depends on. Expected downtime: seconds (flip) to a minute (restart for the stateful two).

**Status: done, 2026-12-08.** `stirling` and `thelounge` (Consul name `irc`) run on k3s, handed off with `bin/k8s-handoff` (a NAS snapshot each) and flipped. The Nomad jobs are stopped, not purged, so `bin/k8s-handoff to-nomad ...` is the rollback. Lessons: a pod's policy that uses `toFQDNs` needs the node firewall to admit Cilium's DNS proxy (the `cilium dns proxy` rules in `os/etc/nftables.conf.j2`), and `toEntities: [kube-apiserver]` must carry a port, because it is the nodes' own addresses. Headlamp (`k8s/platform/headlamp/`) was added alongside as a new service.

### Phase 2: Media clique (M)

`jackett`, `deluge`, `jellyfin`, `sonarr`, `radarr`. A **closed component**: every edge among them stays inside the clique, and none touches a hub. Shared `/clusterdata/media`. Specifics:

- `jellyfin` uses Quicksync (`/dev/dri`), available on all three nodes.
- `sonarr`/`radarr`'s `exec2` "await-deluge" tasks become init containers.
- `deluge`'s public TCP port (52520) goes through the **external** Traefik on Nomad until Phase 8, which needs a static TCP route to the k3s deluge service.
- Move `jackett` and `jellyfin` first, then `deluge`, then `sonarr`/`radarr`, re-checking the download loop end to end.

Expected downtime: minutes, scheduled. Watch for: hardlink and permission behavior on the media NFS path.

### Phase 3: Satellites on the bridge (M)

`teslamate`, `mqtt-explorer`, `rtl433`, `omada-exporter`, `omada-mcp`, `esphome`. Low-stakes consumers of the hubs. **This is where the bridge gets exercised under real, non-critical load** before anything the family depends on uses it.

- `rtl433` is pinned to nomad0 (the SDR radio), so it needs a node label and a device mount. It feeds temperature and sensor data to MQTT, which Home Assistant and maramon consume. A short gap in readings is tolerable, but check that readings resume.
- `esphome` runs on the host network (static port 6052, mDNS and the `10.0.20.0/24` device VLAN), so it becomes a `hostNetwork` pod pinned to a node.
- `omada-exporter` and `omada-mcp` depend on the Omada controller, which stays on the bastion.

### Phase 4: Observability (M)

`monitoring` (Prometheus and the blackbox exporter), `grafana`, `victorialogs`, `vector`, `x509-exporter`. These move **before** the hubs because `grafana` consumes `postgres`, and no Nomad-side consumer may remain when a hub moves.

- Dashboards and alert rules written against Nomad and Consul labels need a parity check **before** the move; "every service moved must have scrape, log, and alert parity" is this phase's gate.
- The homelab dashboard polls the Consul catalog, which k3s services are not in. Decision 4 settles whether to sync k3s services into Consul or rework the dashboard's data source.
- `vector` is a `system` job reading Docker logs; the k3s version is a DaemonSet reading pod logs. Keep Nomad's running until Nomad is retired.

### Phase 5: Identity and photos (M)

`pocket-id`, `immich`.

- **`pocket-id`** (OIDC for Vault and Nomad, internet-facing, uses `postgres` via the bridge): pre-mint an SSH cert and Vault token immediately before the window, since you cannot log in while it is down. Keep the window short with the rollback ready. Both its internal and external names must flip.
- **`immich`** (internet-facing, GPU, its own database directory on NFS, ML cache): move as one unit. Note the large library on NFS (confirm size first).

### Phase 6: Home core (L; the WAF-critical phase)

Order inside the phase matters. See [section 6](#6-the-two-services-that-must-stay-up-home-assistant-and-maramon).

1. **`maramon`.** Stateless, so it is flipped, not stopped.
2. **Home Assistant clique** in one window: `zwave-js` (pinned to nomad1), `nut` (pinned to nomad2), then `homeassistant`, then `homeassistant-mcp`.

### Phase 7: Hubs (L)

By now every consumer is on k3s, so hubs move with **no bridge needed in reverse**:

1. `go2rtc` (consumers: HA, maramon; static ports 8554/8555 for RTSP and WebRTC, GPU).
2. `mosquitto` (every consumer reconnects; schedule a few minutes).
3. `postgres` (last; fenced handoff; NFS data directory; verify the restart and the `recorder`).

Then retire `hub-bridge`.

### Phase 8: Edge and infrastructure

`traefik-ingress` (external), `coredns`, `adguard`, `docker-registry`, `cloudflare-ddns`, `tailscale`, `cluster-config-snapshotter`, `weekly-maintenance`, and the bastion (below). These are LAN-wide or internet-wide, so each gets its own window and its own decision.

- **External ingress.** Until it moves, route moved services from the Nomad external Traefik to the k3s internal Traefik (static route with the Host header preserved) so no mesh bridging is needed. When it moves, give it a MetalLB address (reusing `10.0.100.109` so the router's port-forward doesn't change) and retire keepalived, as described in [section 11.2](#112-retire-keepalived-in-favor-of-metallb). Preserve the geoblock plugin and the ACME state.
- **DNS.** `coredns` (system job) and `adguard` are the LAN's resolvers. They stay on Nomad until this phase (decision 7), but since Nomad is going away they **must** be given a new home here: a host-port DaemonSet on k3s, or plain systemd units managed by Ansible. That choice is made in this phase, after the rest has moved (and with the `i.falconindy.com` app names in [11.3](#113-move-app-names-to-ifalconindycom-decision-10) in mind, which make its configuration static), and it also replaces the per-name flip mechanism (a wildcard record takes over once nothing is left on Nomad).
- **`cluster-config-snapshotter` and `weekly-maintenance`** become CronJobs or Ansible and systemd timers.
- **Bastion** (decision 9). It stays out of k3s. When Nomad is retired, `omada-controller` becomes a container under a systemd unit managed by Ansible (host network, the same fixed ports, data on the NFS share), and `node-exporter` and `vector` become plain host services there. This also removes a round-trip: today vault-agent renders the controller's certificate on bastion, pushes it into Vault KV, and the Nomad job reads it back and restarts on change. A host-level container can bind-mount the files vault-agent already renders and be reloaded by the agent's own exec, so `omada-push-kv.sh` and the KV copy can go. Bastion is therefore the **last Nomad client standing** and is removed in Phase 9. Its Consul client stays as long as Consul does.

### Phase 9: Retire Nomad (the intended end state)

Purge the old jobs, remove the Nomad workload-identity tofu modules and the intentions, stop the Nomad clients and servers, and remove the `nomad` Ansible role, its firewall rules and its Vault and Consul wiring. **Consul stays** (Vault's registration, the host agents, `.consul` DNS, the catalog sync and the KV flip list) until the separate decision in [section 11](#11-after-the-migration). There's still no deadline: if you stop at any earlier phase, the hybrid keeps working.

## 6. The two services that must stay up: Home Assistant and maramon

**What "always available" can mean.** `maramon` is stateless, so it can be genuinely seamless. Home Assistant is a stateful singleton on one NFS directory with a database and exclusive USB hardware, so it cannot be seamless: there will be a short planned gap while the old instance stops and the new one starts. My assumption, to confirm in decision 1, is that a **rehearsed outage of about 2 to 4 minutes at a time of your choosing** is acceptable. Anything stricter would need Home Assistant clustering, which doesn't exist.

### What this plan does to protect them

- **They move late,** after about six phases of real workloads have proven the platform.
- **Their Nomad jobs are not touched** until their own cutover. The bridge is additive, and the hubs move after them.
- **Their config stays valid in both worlds.** A forwarder sidecar provides the same loopback ports (`1883`, `1984`, `3493`, `3000`, `5432`), so Home Assistant's config directory needs no edits and **works under either scheduler**. Rolling back is just restarting the old job.
- **The cutover is one window,** with a rehearsal beforehand.

### maramon (move first in Phase 6)

Stateless: no volumes, secrets from `kv/default/maramon`, depends on `mosquitto` and `go2rtc`.

1. Deploy a k3s copy against the bridge (its `MQTT_HOST` and stream URL point at the bridge endpoints).
2. **Safe to run alongside the Nomad copy** (verified from the source, see [section 8](#8-verification-results)): it only subscribes to MQTT with a random client ID and never publishes, and Huckleberry is read on demand and cached, with writes only when someone presses a button in its UI. Shadow it for days and compare.
3. Flip `maramon.service.home`. Expected gap: **none**.
4. Rollback: un-flip.
5. **Change `~/code/maramon/deploy.sh`** in the same step. It currently builds, pushes and runs `nomad stop maramon && nomad run …/maramon.hcl`, so it must switch to a `kubectl` rollout (it will also stop having a stop-then-start gap on every deploy).

### Home Assistant (the last move in Phase 6)

**Rehearse first.** Clone the config directory and a database dump into an isolated namespace with default-deny network policy (no LAN, no hubs). Start Home Assistant there to prove the image, config, database migration and integrations load, **without ever touching real devices or the production database**.

**The window**, with `zwave-js`, `nut` and `homeassistant-mcp` as one clique:

1. Take a Btrfs snapshot of `clusterdata` on the NAS ([section 8](#8-verification-results)) and a Home Assistant backup. Pre-mint your SSH cert.
2. Stop `homeassistant`, then `zwave-js` (this releases the exclusive Z-Wave stick) via the fenced handoff.
3. Start `zwave-js` on nomad1 and `nut` on nomad2 (the pinned nodes), then `homeassistant`.
4. Health-check: web UI, MQTT connected, Z-Wave nodes alive, recorder writing, camera streams.
5. Flip `ha.service.home`, then route the external name through the external Traefik to the k3s one.
6. Soak with a **rollback trigger** (for example "any Z-Wave node dead after 10 minutes"): stop the k3s pod, `nomad job run` the old job.

**Expected gap:** about 2 to 4 minutes. Z-Wave nodes and MQTT clients reconnect on their own. Pick a time when automations don't matter.

## 7. Risk register

| Risk                                                                        | Mitigation                                                                                             |
| --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| Two writers corrupt NFS data (postgres, mosquitto, HA, zwave-js)            | Fenced handoff protocol (3.3); Deployments committed at `replicas: 0`; NFS snapshot before each window |
| The bridge becomes a single point of failure for HA and maramon             | Two bridge instances; the bridge exists only between P6 and P7; alerts on bridge health                |
| Operational lockout when `pocket-id` moves                                  | Pre-minted cert and token; short window; rollback ready; break-glass Vault recovery already documented |
| keepalived VIP coupling breaks external access                              | Design in P8; keep route-through-k3s-Traefik until then                                                |
| Stateful singleton restarts (HA recorder, MQTT clients) cause visible blips | Windows chosen by you; automatic reconnects verified in rehearsal                                      |
| Dashboards and alerts silently stop covering moved services                 | Parity gate before every move; Prometheus scrapes both worlds from P0                                  |
| USB devices cannot fail over                                                | Same as today; node labels pin; document recovery if a node dies                                       |
| No `auto_revert` on Deployments                                             | Manual `kubectl rollout undo`; staged rollouts; the manifest notes the gap                             |
| Docker FORWARD policy or masquerade surprises on hub traffic                | Spike in P0.5 before any consumer depends on it                                                        |
| Too much work in flight at once                                             | One clique at a time; each phase has a soak and an exit gate                                           |

## 8. Verification results

Checked read-only on 2026-12-06. Items marked **open** still need an answer before the phase named.

| Question                                        | Finding                                                                                                                                                                                                                                                 | Effect on the plan                                                                                                                                                                                                                                                    |
| ----------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Does Home Assistant use host Bluetooth?         | **No.** `bluetoothd` is inactive on all three nodes. HA's three `bluetooth` entries are the nodes' own `hci0` adapters, all with `source=ignore`. The `ha_hatch` entry is a cloud account, not a Bluetooth link.                                        | No node pinning for Bluetooth. The `/run/dbus` mount looks vestigial; prove it by omitting it in the rehearsal.                                                                                                                                                       |
| What does HA connect to?                        | 49 config entries: ESPHome ×3 (including the garage door opener on the device VLAN), Reolink ×2, Tapo, Roborock, Cast, DLNA ×4, HomeKit, MQTT, Z-Wave, NUT, go2rtc, Synology DSM, and **`cloud` (Nabu Casa)**. Recorder uses Postgres via a secret URL. | **Open (P6 rehearsal):** a pod must reach the `10.0.20.0/24` device VLAN the way the Nomad bridge does today. `cloud` is a second remote-access path that doesn't depend on the external Traefik, so it keeps working through the cutover.                            |
| Where do the critical services run now?         | `homeassistant` **and** `maramon` both on nomad0. `go2rtc` and `zwave-js` on nomad1. `mosquitto`, `postgres` and `nut` on nomad2.                                                                                                                       | nomad0 is already a shared single point of failure for both WAF services. Placement on k3s can be spread without changing replica counts.                                                                                                                             |
| Data sizes (for snapshots and rehearsal clones) | `media` 896 GB, `prometheus` 129 GB, `immich/library` 36 GB, `immich/model-cache` 2.5 GB, `postgres` 1.3 GB, `homeassistant` 974 MB, `grafana` 831 MB, `immich/db` 318 MB, `zwave-js` 19 MB, `mosquitto` 52 KB.                                         | HA and Postgres rehearsal clones are small and quick. State is moved by remounting the same NFS path, never copied, so size only matters for snapshots.                                                                                                               |
| Does the NAS support snapshots?                 | **Yes.** `/volume1` is Btrfs (4.2 TB free), and `clusterdata` is a real Btrfs subvolume. **No snapshots exist today** (`@sharesnap` is empty). Passwordless `sudo` works for `nasty`.                                                                   | Add a small `bin/nas-snapshot` script (`btrfs subvolume snapshot -r`) and take one before each stateful window. A recurring schedule is worth adding regardless. Whether the Snapshot Replication package is installed is **open** (not needed for manual snapshots). |
| Is maramon safe to run twice?                   | **Yes**, from its source (`~/code/maramon/server.py`). MQTT is subscribe-only with a random client ID. Huckleberry is read on demand and cached, with writes only from user actions. It is stateless.                                                   | Shadow-run and flip with no gap ([section 6](#6-the-two-services-that-must-stay-up-home-assistant-and-maramon)). Its `deploy.sh` must change at cutover.                                                                                                              |
| go2rtc networking                               | WebRTC candidate is the node's host address on 8555, RTSP on 8554, API on 1984, three camera streams, GPU for ffmpeg. HA camera views go through the `hass-web-proxy` integration.                                                                      | In k3s: `hostPort` for 8554/8555 and the candidate set from the node's host IP (the downward API). No pin to a specific node.                                                                                                                                         |
| Do scheduled etcd snapshots run?                | **Yes.** They appear at 00:00 and 12:00 (15.6 MB each), alongside the manual `pre-join` one.                                                                                                                                                            | Local to each node only. Copying them off-node is still item 0.9.                                                                                                                                                                                                     |

**Open items:** pod-to-device-VLAN reachability (rehearsal), whether the Snapshot Replication package is installed (optional), and the retention behind Prometheus's 129 GB (a sizing question for P4, not a blocker).

## 9. Alternatives considered

- **Join k3s to the Consul mesh (`consul-k8s`).** Keeps mTLS and the intentions and needs no forwarders. Rejected as the default: it makes Consul load-bearing for the _new_ platform, adds a sidecar injector and dataplane per pod, needs Kubernetes auth and ACL work in tofu, and has known friction with Cilium. Revisit only if the hub list grows beyond the three.
- **Move hubs first.** Would force edits to the Home Assistant and maramon Nomad jobs and a reverse bridge, so it is the more dangerous order for the WAF services.
- **A big-bang cutover.** Ruled out by your constraint.
- **Dropping the Nomad internal Traefik to one instance** to make ACME possible. Rejected: the old names ride it too, so Home Assistant and maramon would depend on a single proxy for months. See [11.3](#113-move-app-names-to-ifalconindycom-decision-10).

## 10. Decisions

Decisions 1 to 9 settled on 2026-12-06. Decision 10 is adopted with its timing still open.

| #   | Decision                       | Choice                                                                                                                                                 | What follows from it                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| --- | ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | Home Assistant outage          | A rehearsed **2 to 4 minute** planned gap, at a time you pick                                                                                          | Rehearsal on an isolated clone and a written rollback trigger, per [section 6](#6-the-two-services-that-must-stay-up-home-assistant-and-maramon).                                                                                                                                                                                                                                                                                                                                   |
| 2   | How k3s reaches the hubs       | A TLS-fronted **`hub-bridge` job on Nomad**, two instances                                                                                             | Additive, so HA and maramon are untouched until their cutover. A new Nomad-side job that exists only between phases 6 and 7.                                                                                                                                                                                                                                                                                                                                                        |
| 3   | Secret delivery                | **Vault Secrets Operator**                                                                                                                             | Existing `kv/data/default/<name>` paths keep working through a templated Vault policy keyed on the service-account name.                                                                                                                                                                                                                                                                                                                                                            |
| 4   | Consul catalog consumers       | **Sync now, rework later** (catalog sync only, no mesh)                                                                                                | Item 0.12. The dashboard, Prometheus and CoreDNS keep working untouched. One extra component to remove later if Consul is retired.                                                                                                                                                                                                                                                                                                                                                  |
| 5   | End state                      | **Nomad is retired.** The Consul question is deferred (see [section 11](#11-after-the-migration))                                                      | Phase 9 is the intended end, not optional. LAN DNS must be rehoused (7). Nothing new is built that would make retiring Consul harder than it is today.                                                                                                                                                                                                                                                                                                                              |
| 6   | Address for the k3s ingress    | **MetalLB in L2 mode** (revised: first chosen as Cilium L2)                                                                                            | Cilium's L2 announcements are documented as incompatible with `externalTrafficPolicy: Local`, which the `internal-only` allow-list needs to see real client IPs (otherwise SNAT makes every client look like a node, which the allow-list passes). MetalLB's election accounts for traffic policy and active endpoints. Pool `10.0.100.200-209`. External ingress keeps keepalived until Phase 8, when MetalLB takes over that address too ([section 11](#11-after-the-migration)). |
| 7   | LAN DNS (`coredns`, `adguard`) | **Stay on Nomad until Phase 8**                                                                                                                        | Because Nomad is going away, Phase 8 must choose a destination (host-port DaemonSet or plain systemd units). It cannot stay on Nomad forever.                                                                                                                                                                                                                                                                                                                                       |
| 8   | Cadence and order              | **Per clique, when you feel ready**; the order is kept as written                                                                                      | No fixed soak time. Each gate still has criteria (quiet alerts, rollback exercised once), but you decide when they are met. Write the gate's start date and outcome at the top of its phase so phases don't drift.                                                                                                                                                                                                                                                                  |
| 9   | Bastion and `omada-controller` | **Bastion does not join k3s.** Omada runs as an Ansible-managed container under systemd                                                                | Your stated intent: `dc2` separates ARM from x86 and keeps everything but Omada out of the main-LAN VLAN, which a Kubernetes node would erode. Also, bastion's stock Raspberry Pi kernel has no BTF and uses 16 KB pages, which would be a Cilium problem if this were ever revisited.                                                                                                                                                                                              |
| 10  | App naming                     | **Adopt `*.i.falconindy.com` for apps only**; infrastructure keeps `.home` and `.consul`. **Timing open:** after the migration, or first as a Phase -1 | If first: the k3s Traefik is the front door, with cert-manager making one DNS-01 issuance and pass-through routes to Nomad's Traefik, which stays at two instances. See [section 11.3](#113-move-app-names-to-ifalconindycom-decision-10).                                                                                                                                                                                                                                          |

## 11. After the migration

Follow-ups, not blockers for any phase.

### 11.1 Consul: retire it or keep it (deferred)

Decision 5 leaves this open on purpose. Choosing catalog sync (decision 4) means Consul stays useful through the migration, so the choice can wait until Nomad is gone. Retiring Consul later would need, at minimum:

- A different way to address Vault, which today registers itself in Consul (`active.vault.service.home`) and is reached through Consul DNS.
- Replacing the catalog sync, which means the dashboard reads Kubernetes directly (a small catalog endpoint or generated JSON built from `IngressRoute` annotations) and Prometheus loses its Consul service discovery for the hosts.
- Replacing `.service.home` and `.consul` name resolution (a wildcard to the ingress address plus whatever serves the zone) and the Consul KV flip list.
- Rewiring the host agents and the ACL tokens that tofu manages.

None of this is needed to finish the migration.

### 11.2 Retire keepalived in favor of MetalLB

MetalLB already announces the internal ingress address (decision 6), so it can manage the external one too, and no second announcer is needed. Today keepalived runs VRRP across nomad0 to nomad2 and floats `10.0.100.109`. The router forwards the internet's traffic to it on port 8443, and a script (`curl 127.0.0.1:8443/ping`) ties the address to the host where `traefik-ingress` is healthy. Once the external Traefik runs on k3s, give it a MetalLB address and remove keepalived.

What to confirm when the time comes (this belongs with the external ingress move in Phase 8):

- **Health-tied failover.** keepalived announces the address only where Traefik answers. MetalLB with `externalTrafficPolicy: Local` was measured on the internal ingress: deleting the Traefik pod on the announcing node moved the address to a node with a ready pod, with 0.6 s of failed probes and recovery 2.3 s after the delete. Repeat the test for the external one, and compare with VRRP's one-second advert interval.
- **Keeping the address.** The router's port-forward targets `10.0.100.109`, so reuse that exact address and nothing outside the cluster changes.
- **What disappears.** The `keepalived` role, the `keepalived_servers` group, the VRRP firewall rule and the health script. Confirm nothing else uses the VIP.

### 11.3 Move app names to `*.i.falconindy.com` (decision 10)

**Adopted; timing open.** Apps behind Traefik get names under `i.falconindy.com` served by split-horizon DNS. Infrastructure keeps `.home` and `.consul`: Vault, Consul, Nomad, the registry and node names are bootstrap-critical and appear in 60+ places.

**Why.**

- The LAN resolver's configuration becomes static: one wildcard for `i.falconindy.com` pointing at the ingress address, `home` and `consul` forwarded to Consul DNS, everything else to AdGuard. The per-service rewrite generator (or a name list in git) goes away, because nothing infrastructural lives under `i.` for a wildcard to shadow.
- A publicly trusted wildcard certificate (Let's Encrypt, DNS-01 on Cloudflare, as the external Traefik already does) replaces the private CA on phones and guest devices.
- App naming no longer depends on Consul DNS or the catalog, which advances the deferred Consul question ([11.1](#111-consul-retire-it-or-keep-it-deferred)).

**What it needs, whichever order you choose.**

- A one-label wildcard `*.i.falconindy.com` (`grafana.i.falconindy.com`, never `a.b.i...`).
- Cloudflare hygiene: no public records, and no wildcard, for `i.falconindy.com` (including those `cfctl` manages). Cloudflare tokens scope by zone, so whatever holds one can edit the whole `falconindy.com` zone; keep it to a single holder.
- Resolver hints. Hosts currently send everything except `~home` and `~consul` straight to Google, so they need a route for the zone to the LAN resolver. How to express that in `systemd-resolved` alongside the existing drop-in still needs checking. Pods get a stanza in `coredns-custom`.
- Tailscale split DNS for the zone when away from home.
- Awareness that clients bypassing the LAN resolver (Android Private DNS pinned to a provider, browser secure DNS) will not resolve these names, and that a real domain leaks such queries to a public resolver.

**Option A: after the migration.** Add it as an _alias_ once services are on k3s, with the resolver serving both names (the wildcard for `i.`, the old list for `.service.home`) until clients have moved. Nothing about the cutovers changes, but each service's clients change URL around its own cutover, which is what the per-name DNS flip otherwise spares Home Assistant and maramon.

**Option B: first, with the k3s Traefik as the front door (recommended; Phase -1).** Move clients to the new names once, up front, and then every later cutover is invisible to them.

How it works:

- **One issuance.** cert-manager runs a single ACME DNS-01 order (Cloudflare) for `*.i.falconindy.com` and stores it in one Secret. Both k3s Traefik replicas load that Secret through the `TLSStore`. This is what the two Nomad instances cannot do, because each runs its own ACME client and Vault cannot issue ACME certificates. The Cloudflare token is delivered by the Vault Secrets Operator, so there is a single holder.
- **One front door.** `*.i.falconindy.com` points at the k3s ingress address from day one, so the new names need **no** flip mechanism at all.
- **A route per service from the start.** While a service is still on Nomad, its `IngressRoute` in k3s passes through to the Nomad Traefik over TLS with the original Host header preserved (the Nomad Traefik's default rule is extended to accept both names). When the service moves, that one object's backend changes to the pod. It is a one-line edit in git, and just as quickly reversible.
- **Nomad's Traefik is untouched** apart from that host-rule addition and one trusted-IPs setting below. It stays at two instances, so the old `.service.home` names keep their redundancy and remain a fallback for as long as both names exist.

Gotchas to verify:

- **Client IP.** The Nomad Traefik distrusts `X-Forwarded-For` unless told otherwise, so its entrypoints need the k3s nodes in their `forwardedHeaders` trusted IPs. Otherwise Home Assistant sees a node address instead of the client, which breaks its trusted-network features and `ip_ban`.
- **TLS between the two Traefiks.** The k3s one must trust the private CA for the pass-through hop. Also check Traefik's SNI-versus-Host protection, since the hop uses a `*.service.home` SNI and an `i.falconindy.com` Host header.
- **Websockets** (Home Assistant) through two hops.
- **k3s is in the path** for the new names. Mitigate by moving non-critical clients first and Home Assistant and maramon last, after the front door has soaked. The old names remain available throughout.
- **Prerequisites.** This is Phase 0 (certificate, Vault auth for the token, the MetalLB address, the DNS target) plus the pass-through routes (item 0.13), so it cannot start before Phase 0 is done.

**The spike (run on 2026-12-06): passed.** cert-manager DNS-01 against Let's Encrypt _staging_, on the existing cluster, with a throwaway Cloudflare token. Nothing in production was touched, and everything it created was removed afterwards.

What it proved:

- **One issuance works end to end.** A single order for `*.i.falconindy.com` produced one Secret. Cloudflare propagation took about a minute, and cert-manager created and then removed its `_acme-challenge` TXT record, leaving nothing behind in the public zone.
- **Both Traefik replicas serve the same certificate.** The two pods returned the identical certificate serial, and the existing `*.service.home` certificate kept working next to it in the same `TLSStore`, matched by SNI. Strict SNI still refused unrelated names.
- **Renewal hot-reloads.** A forced renewal updated the Secret in place and both replicas served the new certificate with **0 restarts and 0 errors**.
- **The zone is clean.** No CAA records, no DNSSEC, and nothing published under `i.falconindy.com`.

What it taught (each is now handled or listed for the real setup):

- **The token needs Zone → DNS → Edit.** With only Zone → Zone → Read, cert-manager finds the zone and then fails listing records with Cloudflare error 10000 ("Authentication error"), which looks like a bad token.
- **The token Secret must not end in a newline.** A pasted token with a trailing newline can break the API header. Load it from a file with `printf %s` or trim it. The real token will come from Vault through the Vault Secrets Operator (item 0.2), not a hand-made Secret.
- **Self-checks must use public resolvers** (`--dns01-recursive-nameservers-only`), already set in `k8s/platform/cert-manager/helmchart.yaml`, so the future split-horizon resolver cannot hide the challenge record from cert-manager.
- **Limits of this test.** The renewal reused Let's Encrypt's recent validation, so it did not run a _second_ DNS-01 round; the first issuance proved that path, and it runs again at a real renewal. Staging certificates are untrusted by design, so browser behavior is untested. Production issuance means pointing the issuer at the production ACME URL. Validity came back around 64 days, with renewal scheduled at about two thirds of it.

What is still unverified for Option B: the pass-through routes to Nomad's Traefik, the trusted forwarded headers, the private CA on that hop, SNI-versus-Host protection, and websockets through two hops (the gotchas above).

**Effect on the plan if done first.** Item 0.1 uses cert-manager with ACME. The flip list (0.4) is needed only for the old names. The Phase 8 resolver is static from the start.

**Rejected alternatives.**

- _Drop the Nomad internal Traefik to one instance and use its own ACME._ The old names ride the same Traefik, so Home Assistant and maramon would go down on every redeploy or node loss for as long as "temporary" lasts, which is until the last service has moved.
- _Issue with cert-manager and push the certificate into Vault KV for the Nomad instances to read_ (the Omada pattern). It keeps k3s out of the path and keeps two instances, but it adds a job that copies the Secret, and it solves a problem that goes away on its own once the k3s Traefik is the front door. A reasonable fallback if putting k3s in the path ever proves unacceptable.

**Recommendation.** Option B, with the k3s Traefik as the front door. Either way, do not rename clients _during_ a cutover.

## Appendix: every job and its phase

| Job                                                | Phase | Notes                                                                                |
| -------------------------------------------------- | ----- | ------------------------------------------------------------------------------------ |
| `static-www`                                       | 1     | Running dark-launch on k3s already                                                   |
| `stirling`, `thelounge`                            | 1     |                                                                                      |
| `jackett`, `jellyfin`                              | 2     | `jellyfin` uses Quicksync                                                            |
| `deluge`, `sonarr`, `radarr`                       | 2     | `exec2` tasks become init containers; deluge TCP via external ingress                |
| `teslamate`                                        | 3     | `mosquitto` and `postgres` via the bridge                                            |
| `mqtt-explorer`                                    | 3     | `mosquitto` via the bridge                                                           |
| `rtl433`                                           | 3     | Pinned to nomad0 (SDR)                                                               |
| `esphome`                                          | 3     | Host network, device VLAN                                                            |
| `omada-exporter`, `omada-mcp`                      | 3     | Omada controller stays on the bastion                                                |
| `monitoring`, `victorialogs`, `x509-exporter`      | 4     | Parity gate first                                                                    |
| `grafana`                                          | 4     | Uses `postgres` via the bridge                                                       |
| `vector`                                           | 4     | System job to DaemonSet on the three servers; a host service on bastion (decision 9) |
| `pocket-id`                                        | 5     | OIDC for Vault and Nomad; pre-mint cert                                              |
| `immich`                                           | 5     | Internet-facing, GPU, own database on NFS                                            |
| `maramon`                                          | 6     | First in the phase; flip, not stop                                                   |
| `zwave-js`, `nut`                                  | 6     | Pinned to nomad1 and nomad2                                                          |
| `homeassistant`                                    | 6     | Last in the phase; rehearsed                                                         |
| `homeassistant-mcp`                                | 6     | After HA                                                                             |
| `go2rtc`                                           | 7     | Static ports, GPU                                                                    |
| `mosquitto`                                        | 7     |                                                                                      |
| `postgres`                                         | 7     | Last hub                                                                             |
| `traefik-ingress`                                  | 8     | keepalived VIP redesign, geoblock, ACME state                                        |
| `traefik` (internal)                               | 0 / 9 | Already running dark on k3s; retire Nomad's at the end                               |
| `coredns`, `adguard`                               | 8     | Decision 7                                                                           |
| `docker-registry`                                  | 8     | Among the last                                                                       |
| `cloudflare-ddns`, `tailscale`                     | 8     | Host network                                                                         |
| `cluster-config-snapshotter`, `weekly-maintenance` | 8     | CronJob or Ansible timers                                                            |
| `node-exporter`                                    | 9     | Runs per host; on bastion it becomes a host service (decision 9)                     |
| `omada-controller`                                 | 8     | Stays on bastion (decision 9): Ansible-managed container, no k3s                     |
