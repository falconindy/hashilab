# k8s/ — manifests for the k3s cluster

The plan is in `K3S_MIGRATION.md`. These are the conventions every manifest here
follows, so each phase doesn't reinvent them.

## Layout and applying

One directory per deployable unit (the thing you apply and roll back together), in one
of two tiers. The tier is not a namespace and not a label; it is whether the unit
replaces a Nomad job:

- `apps/<name>/` has a Nomad job it replaces and moves over with `bin/k8s-handoff`.
  It lives in a `lab.home/network-policy: baseline` namespace and is committed at
  `replicas: 0` until its handoff, then at `replicas: 1` (git states what runs; see
  "Stateful services").
- `platform/<name>/` is everything the cluster runs for itself: charts (`helmchart.yaml`),
  the network policy baseline, RBAC, observability, Headlamp. These live in namespaces the
  baseline leaves alone, and nothing hands them off.

**File names.** Lowercase, kebab-case, `.yaml`. A file is named for what is in it, not for
the app, so the same name means the same thing in every directory:

| File             | Holds                                                                                                                                  |
| ---------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `workload.yaml`  | The Deployment, StatefulSet, DaemonSet or CronJob, with its Service and, if nothing else declares it, the Namespace and ServiceAccount |
| `policy.yaml`    | The `CiliumNetworkPolicy`                                                                                                              |
| `route.yaml`     | The Traefik `IngressRoute`                                                                                                             |
| `vault.yaml`     | The `VaultAuth` and `VaultStaticSecret`s that deliver the app's secrets                                                                |
| `storage.yaml`   | The `PersistentVolume` and `PersistentVolumeClaim` pair                                                                                |
| `config.yaml`    | A ConfigMap that is large enough not to sit inside `workload.yaml`                                                                     |
| `namespace.yaml` | The Namespace, when the unit has no workload to put it beside                                                                          |

Beyond those, name the file after what it holds (`database.yaml`, `rbac.yaml`,
`certificate.yaml`, `helmchart.yaml`). Three more rules:

- **One workload per directory is `workload.yaml`.** A directory with several workloads names
  each file after its workload (`apps/media/` has `sonarr.yaml`, `radarr.yaml`, ...;
  `platform/observability/` has `prometheus.yaml`, `vector.yaml`, ...), and the shared pieces
  keep their role names.
- **A platform unit with a single file names it after the unit** (`consul-snapshot.yaml`);
  the moment it has a second file, that one becomes `workload.yaml`.
- **Generated or upstream files keep their upstream names** (`flux/gotk-components.yaml`,
  `flux/units.yaml`).

`kustomization.yaml` is present only when a unit needs one (it generates a ConfigMap, uses a
base such as `platform/home-ca`, or sets the namespace). Without one, Flux applies every file in the
directory; with one, only what it lists, and `bin/k8s-lint` fails on a file it leaves out.

A `HelmChart` object lives in `kube-system` wherever its directory is, so the
namespace is never the key. Always `--dry-run=server` first. Files that need CRDs from
a chart (Traefik `IngressRoute`, cert-manager `Certificate`) are applied after that
chart.

## Access: kubectl from the laptop

`k8s/kubeconfig.yaml` logs in through pocket-id (passkey) with the `kubectl oidc-login`
plugin (kubelogin, `kubectl krew install oidc-login`). It holds only public values.
Access is by pocket-id **group**: members of `k8s-admins` are cluster-admin
(`k8s/platform/rbac/oidc-admins.yaml`), so adding or removing an admin is done in pocket-id.

```bash
export KUBECONFIG=$PWD/k8s/kubeconfig.yaml
kubectl get nodes                                  # browser opens for the passkey
kubectl apply --dry-run=server -f k8s/<app>.yaml
```

There is no VIP in front of the three API servers: the default context (`k3s-nomad0`) uses nomad0,
and `--context k3s-nomad1` or `k3s-nomad2` reach the others. **Break-glass:** if
pocket-id is down, `ssh nomad0.m.falconindy.com k3s kubectl ...` uses the node's own admin
credentials and needs neither pocket-id nor OIDC. Before OIDC is switched on (or if
you have not set up the plugin), apply through a server:

```bash
ssh nomad0.m.falconindy.com k3s kubectl apply -f - < k8s/<app>.yaml
```

## Mirror the Nomad job

- **Replicas and rollout follow the Nomad job.** Only the internal `traefik` job
  declares redundancy (`count = 2`); everything else runs one copy. Don't add
  replicas "because Kubernetes".
- **Security context mirrors the job's** `cap_drop`/`cap_add`/`security_opt`:
  `capabilities.drop: ["ALL"]` plus the same `add` list, and
  `allowPrivilegeEscalation: false` for `no-new-privileges`.
- **Resources:** `requests` from the job's `cpu`/`memory`, and a memory `limit`
  equal to `memory` (or `memory_max` where the job sets one).
- **Probes** mirror the job's `check` blocks.
- **Pinned images**, so Renovate (`renovate.json`) can bump them. `:latest` images
  from the private registry pull with the default `Always` policy, which is what
  `force_pull` does.

## Apps that trust only a loopback proxy (Sonarr, Radarr)

Behind the Nomad mesh these apps saw their Envoy sidecar on loopback and believed the client
address it forwarded, so "no login from local addresses" worked. They believe an
`X-Forwarded-For` **only from a loopback connection**, so behind Traefik, which connects from a
pod address, they demand a login and build `http://` redirect URLs (a dead end when only
`websecure` has a route). Their own setting fixes it: put the pod network in `TrustedNetworks`
(`<TrustedNetworks>10.42.0.0/16</TrustedNetworks>` in `config.xml`, edited while the app is
stopped). Then a LAN client is local and a public address still gets the login. It is not
`ASPNETCORE_FORWARDEDHEADERS_ENABLED`, which these apps ignore. Verify by the **first**
response (a 200, not a redirect), never by following redirects: that is how this was once
missed.

## Storage

State lives on the NAS share, mounted at `/clusterdata` on every server. A pod does
**not** mount it with a `hostPath`: Pod Security forbids `hostPath` volumes (at `baseline`
and above), so an administrator declares the directory as a `PersistentVolume`, bound by
`claimRef` to one claim in one namespace, and the pod mounts the claim. Only what is
declared can be mounted, and no other namespace can claim it. It is still the identical
bind-mount model as the Nomad job (the PV is a `hostPath` volume under the hood), needs no
per-pod NFS mount, and keeps host-level ownership exactly as it is today.

```yaml
# In the pod:
volumes:
  - name: data
    persistentVolumeClaim: { claimName: <service>-data }
---
# Beside it (see apps/thelounge/workload.yaml; bin/k8s-lint checks the pairing):
apiVersion: v1
kind: PersistentVolume
metadata: { name: <service>-data }
spec:
  capacity: { storage: 1Gi } # not enforced for a hostPath; a label for humans
  accessModes: [ReadWriteOnce] # ReadOnlyMany for content the pod only reads
  persistentVolumeReclaimPolicy: Retain
  storageClassName: ""
  claimRef: { namespace: <ns>, name: <service>-data }
  hostPath: { path: /clusterdata/<service>, type: Directory }
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: <service>-data, namespace: <ns> }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ""
  volumeName: <service>-data
  resources: { requests: { storage: 1Gi } }
```

One directory per service with several subdirectories (stirling) is one volume with a
`subPath` per mount. The share is an autofs mount, so the first access mounts it. Match
the user the Nomad job runs as with `securityContext.runAsUser`/`runAsGroup` (for example
`999:999` for postgres). `fsGroup` has no effect on a `hostPath`.

**Pod Security.** The API server enforces `baseline` on every namespace by default
(`os/etc/rancher/k3s/psa.yaml.j2`) and warns about anything short of `restricted`. A new
app namespace states its own level in its `Namespace` manifest: `restricted` when the
container runs as non-root with every capability dropped (thelounge), `baseline` when it
must start as root and add a few capabilities back (the linuxserver images, stirling,
nginx), with the reason beside the label. Namespaces the levels would break (`kube-system`,
`metallb-system`, `observability`) are exempt in `k3s_psa_exempt_namespaces`. A privileged
pod is never the answer; devices go through a device plugin.

**User namespaces** (`hostUsers: false`) are a cheap container-escape mitigation and work
on these nodes, but **only for pods with no volume from the NAS**: the share cannot be
ID-mapped, so a pod that mounts a PVC or hostPath on it fails to start with `failed to set
MOUNT_ATTR_IDMAP ... invalid argument`. Set it on stateless pods (the public edge, with
only ConfigMap and Secret volumes, is the first); `bin/k8s-lint` rejects the combination.

A PersistentVolume on a `hostPath` ties the pod to nodes that mount the share, which is all three servers
and not the bastion (it is not in the cluster, by decision 9).

## Secrets from Vault

The Vault Secrets Operator replaces the Nomad job's `vault {}` and
`template { secret ... }` blocks. The Vault side is `tofu/modules/vault/k8s-wi`:
a pod's service-account token (audience `vault`) logs in to the `jwt-k8s` method
and gets a token that can read **`kv/default/<its own namespace>/*`** and nothing
else. The first path segment stays `default` because that is the Nomad namespace
every existing secret lives under, so **name the namespace after the Nomad job**
and the job's existing secret at `kv/default/<job>` is found unchanged.

Each app namespace carries its own ServiceAccount and VaultAuth, because the
namespace in the token must be the app's, so one shared auth object would scope
every workload to the operator's own namespace:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: { name: <app>, namespace: <app> }
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: { name: default, namespace: <app> }
spec:
  vaultConnectionRef: vault-secrets-operator-system/default
  method: jwt
  mount: jwt-k8s
  jwt: { role: k8s-workloads, serviceAccount: <app>, audiences: [vault] }
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultStaticSecret
metadata: { name: <name>, namespace: <app> }
spec:
  vaultAuthRef: default
  mount: kv
  type: kv-v2
  path: default/<app> # the same path the Nomad job reads
  refreshAfter: 60s
  destination: { name: <secret-name>, create: true }
```

Pods reach `vault.service.home` because `platform/coredns-custom/coredns-custom.yaml` forwards the `home`
and `consul` zones to the LAN resolvers.

## Consul is frozen

Consul retires after Nomad (K3S_MIGRATION.md, decision 14 and Phase 9b). Until then everything that
uses it keeps working, and **nothing new is built on it**. What k3s still gets from Consul, so you
know what you are not extending:

- the **`dns/flip/<name>` keys** in Consul's KV store, which point a name at the k3s Traefik;
- **DNS**: `.service.home` and `.consul` names reach pods through CoreDNS, which forwards them to
  the LAN resolvers, which ask Consul (`vault.service.home`);
- **Prometheus** (on k3s since Phase 4), which finds the Nomad-side targets (the nodes, Vault, Traefik,
  CoreDNS, the sidecars) through the Consul catalog, anonymously, with `datacenter: global`;
- **tofu**: the mesh's default intentions (`tofu/modules/consul/`).

The rules, from now on:

1. **No new Consul tofu**: no new intention, ACL policy or token for a k3s workload.
2. **No `consul.hashicorp.com/service-sync` annotation.** A tile on the dashboard is an annotation on
   the service's IngressRoute (next section), and a `.service.home` name is a `dns/flip/<name>` key.
   `bin/k8s-lint` fails on any manifest that carries it (the catalog sync was removed in Phase 4).
3. **No new consumer of Consul DNS.** Address a service on k3s as `<service>.<namespace>.svc`.
   There is no sanctioned user left.
4. **No new Prometheus job that discovers through Consul** for a k3s target: use Kubernetes pod
   discovery like the other `k3s-*` jobs (`omada-exporter` moved to it in Phase 4).
5. **No new keys in Consul's KV store.** The flip list is the only use.

Each existing use leaves when the thing that reads it moves (the dashboard's feed in Phase 4, the
flips with the Nomad Traefik); Phase 9b removes what is left.

## Showing a k3s service on the dashboard

The homelab dashboard builds its tiles from the cluster's **IngressRoutes**, not from Consul: an
IngressRoute annotated `lab.home/dashboard: "true"` is a tile. The page lists them every 30 s through a
read-only proxy that the dashboard's own nginx serves under `/k8s/` (`apps/static-www`: a loopback-only
`kubectl proxy` sidecar whose ServiceAccount may only _list_ IngressRoutes), because a browser cannot
call the API server (401 without credentials, an untrusted certificate, no CORS headers).

```yaml
kind: IngressRoute
metadata:
  annotations:
    lab.home/dashboard: "true"
    # lab.home/dashboard-uri: /dashboard/        # open the tile at a path, not at /
    # lab.home/dashboard-workload: <deployment>  # when the Deployment is not named like the route's Service
    # lab.home/dashboard-nomad-job: <job>        # front-door routes of Nomad-hosted services: the Nomad UI link
```

- **Name and link** come from the route's own host: the `.i.falconindy.com` one if it has one (the tile's
  name is that host's first label), else the first host.
- **Health** comes from Prometheus, which the page already polls: a k3s tile by its Deployment's
  available against desired replicas (the Deployment is the route's Service name, or the `-workload`
  annotation), a Nomad-hosted tile (a front-door route, which forwards to `nomad-traefik`) by the worst of
  its Consul checks, as the consul-exporter reports them. A tile Prometheus has no answer for shows
  UNKNOWN, never healthy, and so does a Deployment scaled to zero.
- **A hidden service** is simply a route without the annotation.
- **The page needs the proxy.** `static-www` must be serving `/k8s/` (`GET /k8s/apis/traefik.io/v1alpha1/ingressroutes`
  returns the list) before a page that uses it is deployed.

## Flipping a name

`<name>.service.home` reaches the k3s Traefik through a `dns/flip/<name>` key in Consul's KV store
(`consul kv put dns/flip/<name> "<why>"`, from inside `bin/supercow`; `consul kv delete` undoes it), which
CoreDNS turns into a rewrite ahead of everything else. The `.i.falconindy.com` name needs no flip. Lessons
from moving services, each found by running it:

- **Flipping a name that other systems call** (found moving VictoriaLogs, 2026-12-11, where all
  three bit at once and no log line was delivered for 14 minutes). A flip changes where the name
  points; it does not check the callers:
  - **The k3s Traefik's allow-list must admit them.** `internal-only` (platform/traefik-internal/config.yaml)
    admits the LANs, the Nomad bridge and the pod network. Requests from Nomad containers reach it
    with a pod-network source address, so a caller is refused (403) unless that network is listed.
    The Traefik's own access log shows the source addresses it refused.
  - **A host without CoreDNS cannot see a flip.** The flip is implemented in CoreDNS. The bastion
    has none: its resolver stub answers `.service.home` from the local Consul agent alone, so a
    flipped name does not resolve there once the Nomad job has gone from Consul. A job that must
    reach a flipped name from the bastion needs the LAN CoreDNS servers (`10.0.100.100`, `.101`,
    `.102`) as its DNS (the Nomad Vector job did, until it was dropped from the bastion), or an
    `.i.falconindy.com` name, which every host's resolver answers without a flip.
  - **Long-lived clients keep the old address.** A sender that never goes idle keeps its HTTP
    connection to the old Nomad Traefik, which answers 404 once the route is gone, and never
    re-resolves. Restart them after the flip (delete a pod; `nomad job restart`).
  - **Nothing buffers an outage.** Vector did not retry-and-backfill: the minutes between stopping
    the old service and the callers recovering are simply absent from VictoriaLogs. Expect a loss
    the length of the gap and keep the gap short.
- **Check the `.i` name too, not only `.service.home`.** A front-door pass-through for the service must
  be deleted and the k3s route given the `.i` host in the same commit, or the name answers 404 once
  the Nomad job is gone (Prometheus and VictoriaLogs both missed this).

## Network policy

The Cilium equivalent of the Consul intentions. Every namespace is default-deny in both
directions **unless** it is labelled `lab.home/network-policy: exempt`, and the app states
what it needs in a `CiliumNetworkPolicy` next to its manifests. A namespace you forget to
label is denied, not allowed, so a new app needs **no label at all**.

1. Write the app's allows (below) and **apply them before the namespace exists** (or at
   least before its pods start), so there is never a moment where the baseline denies what
   has not been allowed yet. The baseline (`network-policy/baseline.yaml`, cluster-wide)
   denies everything except DNS to the cluster resolver, including traffic between pods of
   the same namespace.
2. Run `bin/k8s-netpol-check` after any change to the baseline or to Cilium. It builds an
   unlabelled and an exempt throwaway namespace and checks every pattern below from real
   pods, including that the unlabelled one is denied. A last phase applies the public edge's
   own policy (`platform/ingress-public/policy.yaml`, as committed) to a pod with the edge's
   labels in a third throwaway namespace, and proves what it may and may not reach; run it
   after any edit to that file (`--no-edge` skips it, `--no-nomad` skips the cases that need
   a Nomad container on the nodes).
3. Existing app namespaces still carry `lab.home/network-policy: baseline`. It is accepted
   and now redundant; leave it or drop it.

The exempt namespaces (`network-policy/exempt-namespaces.yaml`: `kube-system`, `traefik`,
`observability`, `cert-manager`, `metallb-system`, `vault-secrets-operator-system`,
`front-door`) are cluster plumbing with many flows, where a mistake takes the cluster
down. **Apply that file before the baseline**, and take a namespace off the list, one at a
time, once it has its own policy. The cluster is IPv4 only, and every `except` list below
is IPv4; add the IPv6 twin if that ever changes.

The patterns (the `from`/`to` side is what to change):

```yaml
# Ingress from a named peer: the Traefik that routes to the app (apps/static-www/policy.yaml).
ingress:
  - fromEndpoints:
      - matchLabels:
          "k8s:io.kubernetes.pod.namespace": traefik
          "k8s:app.kubernetes.io/name": traefik
    toPorts: [{ ports: [{ port: "8080", protocol: TCP }] }]

# Pods of one app talking to each other (an app with several Deployments):
ingress: [{ fromEndpoints: [{}] }]
egress: [{ toEndpoints: [{}] }]

# Egress to a Nomad service through its Traefik (nodes, port 443):
egress:
  - toEntities: [host, remote-node]
    toPorts: [{ ports: [{ port: "443", protocol: TCP }] }]

# Talking to the Kubernetes API (an operator or controller), as Headlamp and the CloudNativePG operator do:
egress:
  # `kube-apiserver` is the API servers' addresses, which are the nodes' own: always
  # give it the port, or it also opens every other port on those nodes.
  - toEntities: [kube-apiserver]
    toPorts: [{ ports: [{ port: "6443", protocol: TCP }] }]

# Egress to ONE external service by NAME (an OIDC provider, an API), as Headlamp does
# for pocket-id (headlamp/policy.yaml). Two rules, both needed: the DNS rule makes
# Cilium proxy this pod's lookups so it learns the name's addresses, and toFQDNs then
# allows exactly those. The baseline's own plain DNS allow does not interfere.
egress:
  - toEndpoints:
      - matchLabels:
          "k8s:io.kubernetes.pod.namespace": kube-system
          "k8s:k8s-app": kube-dns
    toPorts:
      - ports: [{ port: "53", protocol: ANY }]
        rules: { dns: [{ matchName: id.falconindy.com }] }
  - toFQDNs: [{ matchName: id.falconindy.com }]
    toPorts: [{ ports: [{ port: "443", protocol: TCP }] }]
# This needs the node firewall to admit Cilium's DNS proxy (the "cilium dns proxy" rules
# in os/etc/nftables.conf.j2); without them every lookup from such a pod times out.

# Prometheus scraping the app's metrics port:
ingress:
  - fromEntities: [host, remote-node, world]
    toPorts: [{ ports: [{ port: "9102", protocol: TCP }] }]
```

How Cilium classifies traffic here, measured and not assumed (each cost a test):

- **A node's address is `host` (its own node) or `remote-node` (another).** Egress to
  a Nomad service or a hub is therefore `toEntities: [host, remote-node]`; naming the
  nodes' IPs with `toCIDR` does not match.
- **A Nomad container (Prometheus, the hub bridge) is `world`**, on the same node and
  across nodes, because its bridge address (`172.26.64.0/20`) is not a cluster
  address. So the scrape allow must say `world`, as above. That means "anything
  outside the cluster that can route to a pod address", in practice the nodes and the
  Nomad containers on them; keep it to the metrics port. A `fromCIDR` for the Nomad
  bridge range does **not** work across nodes.
- **The kubelet's health probes need no rule**, and a node can always reach the pods
  on itself; reaching pods on other nodes needs an allow.
- **An empty `ingress: [{}]` or `egress: [{}]` rule** selects no peers but switches
  enforcement on for that direction, which is how the baseline denies everything.

## Stateful services: one writer, ever

Services whose state is one directory (postgres, mosquitto, homeassistant,
zwave-js, ...) must never run on both schedulers, and never two pods at once on one
scheduler: their Deployment sets `strategy: { type: Recreate }`, because the default
RollingUpdate starts the new pod before stopping the old one. `bin/k8s-lint` fails a
Deployment that writes to a PersistentVolumeClaim and does not. Commit the Deployment with
`replicas: 0` and move it with the fenced handoff, which stops and verifies the
old side before starting the new one and is its own rollback. **After the handoff, commit
`replicas: 1`.** The 0 only exists to stop an apply from starting a second writer beside
the Nomad copy; once that copy is gone it is a falsehood, and anything that applies the
file (a plain `kubectl apply`, which put an app's count back to 0 and removed its pod on
2026-12-11, or Flux, which does it on every reconcile) would stop the app:

```bash
bin/nas-snapshot create pre-<service>                     # instant restore point
bin/k8s-handoff to-k3s   <nomad-job> <namespace>/<deployment> --dry-run
bin/k8s-handoff to-k3s   <nomad-job> <namespace>/<deployment> --snapshot   # suspends the Flux unit, commits replicas: 1
git push                                                                    # yours; the tool never pushes
bin/k8s-handoff resume   <namespace>/<deployment>                           # refuses until Flux has fetched the commit
bin/k8s-handoff to-nomad <nomad-job> <namespace>/<deployment>               # rollback, same bracket
```

The Nomad job is stopped, never purged, until the clique has soaked.

## Devices

**The Intel GPU** (`/dev/dri` for Quicksync, used by Jellyfin, and later immich and go2rtc)
comes from the device plugin in `platform/intel-gpu-plugin/`. A pod asks for it and nothing
else, with no hostPath, no `privileged` and no `supplementalGroups`:

```yaml
resources:
  limits:
    gpu.intel.com/i915: 1
```

The runtime gives the device nodes to the pod's own `runAsUser`/`runAsGroup`, so any user works
(proved with a non-root transcode on all three nodes, K3S_MIGRATION.md Phase 2 item 7). Each
node advertises three slots, so up to three containers share its one GPU. The plugin's own
namespace is the one place a `hostPath` is allowed: it is labelled Pod Security `privileged`,
and `bin/k8s-lint` allows `hostPath` only in a namespace carrying that label (or an exempt one).

**A USB device** (the RTL-SDR dongle that `rtl433` reads) comes from
`platform/generic-device-plugin`, which advertises it as `lab.home/rtl-sdr` and, like the GPU,
needs a pod to ask for nothing else:

```yaml
resources:
  limits:
    lab.home/rtl-sdr: 1
```

It selects the device by USB vendor and product, not by `/dev/bus/usb/<bus>/<device>`, so a
re-plug does not break it, and the pod sees that one device node and nothing else on the bus.
The node keeps the host's ownership (containerd here has `device_ownership_from_security_context
= false`), so a non-root pod needs the owning group: `supplementalGroups: [46]` (`plugdev`) for
the dongle. To add a device, add another `--device` to the DaemonSet's arguments. Two things
that do **not** work, both tried: a `hostPath` of the device node (the container's device
cgroup still refuses to open it without `privileged: true`), and a pod's `cdi.k8s.io`
annotation (containerd has CDI enabled here but only takes devices from a device plugin or DRA,
and logged nothing for the annotation).

**A pod that needs the host network** (`esphome`) is the other thing only `privileged` allows.
Label its namespace that way and state why in a `lab.home/privileged-reason` annotation, which
`bin/k8s-lint` requires. A host-network pod is not a Cilium endpoint, so no network policy
applies to it: its exposure is the node firewall's port (`firewall_job_ports`).

## Node loss

A pod gets a 30 s `not-ready` and `unreachable` toleration when it is created (set on the
API server by `k3s_node_loss_toleration_seconds`, item H2), so a singleton on a dead node
is rescheduled instead of waiting the Kubernetes default of 300 s. **Measured on
2026-12-10** (a node's k3s stopped and its shims killed, with a `stirling` pod on it): the
node was marked NotReady after about 70 s, the replacement was created about 30 s later,
and it was serving 23 s after that, **about 2 minutes from the failure** against about 6.5
minutes at the default. Most of it is the control plane noticing the node is gone, which is
not tuned. The old pod stays `Terminating` until the node returns and never runs beside
the replacement. A pod created before the setting keeps the old value until it is
recreated. A workload that must not move sets its own `tolerations`.

## Checks

```bash
bin/k8s-lint            # static: Recreate on writable state, no pod hostPath, PV/PVC pairing, Pod Security labels
                        # (privileged only with a stated reason), no two IngressRoutes claiming one host on one
                        # entrypoint, and every copy of the home CA identical
bin/k8s-netpol-check    # live: the network policy matrix, from real pods
```

## Open

- **The Z-Wave stick** (Phase 6, with Home Assistant): the radio is settled (see Devices
  below) and the stick should take the same route, another `--device` entry in
  `platform/generic-device-plugin`. A serial adapter is a `/dev/ttyUSB*` or `/dev/ttyACM*`
  node, which that plugin also handles; check its group (`dialout`) and whether the stick
  must stay at a fixed path for Home Assistant's own config.
