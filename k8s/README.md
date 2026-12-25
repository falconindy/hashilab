# k8s/ — manifests for the k3s cluster

Flux reconciles this tree onto the k3s cluster. These are the conventions every manifest
here follows.

## Layout and applying

One directory per deployable unit (the thing you apply and roll back together), in one
of two tiers. The tier is not a namespace and not a label; it is whether the unit is a
service of the lab or the cluster's own machinery:

- `apps/<name>/` is a service the lab runs for its users (Grafana, Home Assistant, the
  media stack, ...), in a namespace of its own.
- `platform/<name>/` is everything the cluster runs for itself: charts (`helmrelease.yaml`, or `helmchart.yaml` for one k3s's own controller still installs),
  the network policy baseline, RBAC, observability, Headlamp. Many live in namespaces the
  baseline leaves alone.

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
`certificate.yaml`, `helmrelease.yaml`, `helmchart.yaml`). Three more rules:

- **One workload per directory is `workload.yaml`.** A directory with several workloads names
  each file after its workload (`apps/media/` has `sonarr.yaml`, `radarr.yaml`, ...;
  `platform/observability/` has `prometheus.yaml`, `victorialogs.yaml`, ...), and the shared pieces
  keep their role names.
- **A platform unit with a single file names it after the unit** (`openbao-snapshot.yaml`);
  the moment it has a second file, that one becomes `workload.yaml`.
- **Generated or upstream files keep their upstream names** (`flux/gotk-components.yaml`,
  `flux/units.yaml`).

`kustomization.yaml` is present only when a unit needs one (it generates a ConfigMap, uses a
base, or sets the namespace). Without one, Flux applies every file in the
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

The default context uses `k8s.i.falconindy.com`, which has one A record per API server, so a node
being down does not matter. `--context k3s-nomad0` (or `-nomad1`, `-nomad2`) names one server, for
when DNS is the thing that is broken. **Break-glass:** if
pocket-id is down, `ssh nomad0.m.falconindy.com k3s kubectl ...` uses the node's own admin
credentials and needs neither pocket-id nor OIDC. Before OIDC is switched on (or if
you have not set up the plugin), apply through a server:

```bash
ssh nomad0.m.falconindy.com k3s kubectl apply -f - < k8s/<app>.yaml
```

## Workload defaults

- **Replicas:** one copy unless the service needs redundancy. Only the internal Traefik runs
  two; don't add replicas "because Kubernetes". The exception is a database on local volumes,
  which runs one instance per node so any node can drain.
- **Security context:** `capabilities.drop: ["ALL"]` plus only the capabilities the container
  needs, and `allowPrivilegeEscalation: false`.
- **Resources:** `requests` sized to what the service uses, and a memory `limit`.
- **Probes** on anything that can wedge without exiting.
- **Priority** (`platform/priority-classes`): `lab-critical` for DNS, ingress, sign-in, home
  automation and what those depend on, `lab-low` for what can wait, nothing for the rest.
- **Pinned images**, so Renovate (`renovate.json`) can bump them. `:latest` images
  from the private registry pull with the default `Always` policy.

## Apps that trust only a loopback proxy (Sonarr, Radarr)

These apps believe an `X-Forwarded-For` **only from a loopback connection**, so behind
Traefik, which connects from a pod address, they demand a login and build `http://` redirect
URLs (a dead end when only `websecure` has a route). Their own setting fixes it: put the pod network in `TrustedNetworks`
(`<TrustedNetworks>10.42.0.0/16</TrustedNetworks>` in `config.xml`, edited while the app is
stopped). Then a LAN client is local and a public address still gets the login. It is not
`ASPNETCORE_FORWARDEDHEADERS_ENABLED`, which these apps ignore. Verify by the **first**
response (a 200, not a redirect), never by following redirects.

## Storage

State lives on the NAS share, mounted at `/clusterdata` on every server. A pod does
**not** mount it with a `hostPath`: Pod Security forbids `hostPath` volumes (at `baseline`
and above), so an administrator declares the directory as a `PersistentVolume`, bound by
`claimRef` to one claim in one namespace, and the pod mounts the claim. Only what is
declared can be mounted, and no other namespace can claim it. The PV is a
`hostPath` volume under the hood, so it needs no per-pod NFS mount and keeps host-level
ownership as it is on the share.

```yaml
# In the pod:
volumes:
  - name: data
    persistentVolumeClaim: { claimName: <service>-data }
---
# Beside it (see apps/thelounge/workload.yaml; bin/k8s-lint checks the pairing):
apiVersion: v1
kind: PersistentVolume
metadata:
  name: <service>-data
  # Namespaces, PVs and PVCs are never pruned: removing the file leaves the object for a person to
  # delete on purpose (bin/k8s-lint requires this).
  annotations: { kustomize.toolkit.fluxcd.io/prune: disabled }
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
metadata:
  name: <service>-data
  namespace: <ns>
  annotations: { kustomize.toolkit.fluxcd.io/prune: disabled }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ""
  volumeName: <service>-data
  resources: { requests: { storage: 1Gi } }
```

One directory per service with several subdirectories (stirling) is one volume with a
`subPath` per mount. The share is an autofs mount, so the first access mounts it. Match
the user that owns the data with `securityContext.runAsUser`/`runAsGroup` (for example
`999:999` for postgres). `fsGroup` has no effect on a `hostPath`.

**Pod Security.** The API server enforces `baseline` on every namespace by default
(`os/etc/rancher/k3s/psa.yaml.j2`) and warns about anything short of `restricted`. A new
app namespace states its own level in its `Namespace` manifest: `restricted` when the
container runs as non-root with every capability dropped (thelounge), `baseline` when it
must start as root and add a few capabilities back (the linuxserver images, stirling,
nginx), with the reason beside the label. Namespaces the levels would break (`kube-system`,
`metallb-system`) are exempt in `k3s_psa_exempt_namespaces`, and one that needs host access
states `privileged` and why (`observability-agents`). A privileged
pod is never the answer; devices go through a device plugin.

**User namespaces** (`hostUsers: false`) are a cheap container-escape mitigation and work
on these nodes, but **only for pods with no volume from the NAS**: the share cannot be
ID-mapped, so a pod that mounts a PVC or hostPath on it fails to start with `failed to set
MOUNT_ATTR_IDMAP ... invalid argument`. Set it on stateless pods (the public edge, with
only ConfigMap and Secret volumes, is the first); `bin/k8s-lint` rejects the combination.

A PersistentVolume on a `hostPath` ties the pod to nodes that mount the share, which is all three servers
and not the bastion (it is not in the cluster).

## Secrets from OpenBao

The Vault Secrets Operator delivers secrets from OpenBao (API-compatible with Vault) as
Kubernetes Secrets. The OpenBao side is `tofu/modules/vault/k8s-wi`:
a pod's service-account token (audience `vault`) logs in to the `jwt-k8s` method
and gets a token that can read **`kv/apps/<its own namespace>/*`** and nothing
else. The first path segment is `default`, the namespace the secrets were created under, so
an app's secret lives at `kv/apps/<app>` and the namespace is named after the app.

Each app namespace carries its own ServiceAccount and VaultAuth, because the
namespace in the token must be the app's, so one shared auth object would scope
every workload to the operator's own namespace. They are the `vault-auth` component
(`components/vault-auth`), which names both after the app's Namespace (the ServiceAccount
`<app>`, the VaultAuth `default`); an app includes it from its `kustomization.yaml`, which
must list every file in the directory (`bin/k8s-lint` checks both):

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [workload.yaml, vault.yaml]
components:
  - ../../components/vault-auth
```

and its `vault.yaml` is only the secret:

```yaml
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultStaticSecret
metadata: { name: <name>, namespace: <app> }
spec:
  vaultAuthRef: default
  mount: kv
  type: kv-v2
  path: apps/<app>
  refreshAfter: 60s
  rolloutRestartTargets: [{ kind: Deployment, name: <app> }]
  destination: { name: <secret-name>, create: true }
```

A running pod does not pick up a rotated value by itself, so every Deployment, StatefulSet or
DaemonSet that reads the Secret is listed in `rolloutRestartTargets` (`bin/k8s-lint` checks it).
The restart follows within `refreshAfter` of the change in OpenBao, so where the value is also
held elsewhere (a database or broker password), change it there at the same time.

Pods reach `vault.i.falconindy.com` and the machines (`<host>.m.falconindy.com`) because
`platform/coredns-custom/coredns-custom.yaml` answers them like the LAN resolvers do.

**Database passwords of the shared cluster** live at `kv/apps/<app>/db` (key `password`, letters
and digits only), read by both the app and the role's declaration in `apps/postgres/roles.yaml`,
which CloudNativePG applies to PostgreSQL. So `bao kv patch` there changes the database and
restarts the app. A new app's role is a `VaultStaticSecret` and a `DatabaseRole` in that file.

## Showing a k3s service on the dashboard

The homelab dashboard builds its tiles from the cluster's **IngressRoutes**: an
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
    # lab.home/dashboard-workload: none          # not a k3s workload (hand-written endpoints): no Headlamp link, no health chip
    # lab.home/dashboard-health: <PromQL>        # with `none`: an indirect signal (nonzero = healthy) to show a chip anyway
```

- **Name and link** come from the route's own host: the `.i.falconindy.com` one if it has one (the tile's
  name is that host's first label), else the first host.
- **Health** comes from Prometheus, which the page already polls: a k3s tile by its Deployment's
  available against desired replicas (the Deployment is the route's Service name, or the `-workload`
  annotation). A tile Prometheus has no answer for shows
  UNKNOWN, never healthy, and so does a Deployment scaled to zero.
- **A hidden service** is simply a route without the annotation.
- **The page needs the proxy.** `static-www` must be serving `/k8s/` (`GET /k8s/apis/traefik.io/v1alpha1/ingressroutes`
  returns the list) before a page that uses it is deployed.

## Network policy

Every namespace is default-deny in both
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
   after any edit to that file (`--no-edge` skips it).

The one exempt namespace (`network-policy/exempt-namespaces.yaml`: `kube-system`) is
cluster plumbing with many flows, where a mistake takes the cluster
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

# Prometheus scraping the app's metrics port (apps/postgres/policy.yaml):
ingress:
  - fromEndpoints:
      - matchLabels:
          "k8s:io.kubernetes.pod.namespace": observability
          "k8s:app.kubernetes.io/name": prometheus
    toPorts: [{ ports: [{ port: "9187", protocol: TCP }] }]
```

How Cilium classifies traffic here, measured and not assumed (each cost a test):

- **A node's address is `host` (its own node) or `remote-node` (another).** Egress to
  a service on the nodes themselves is therefore `toEntities: [host, remote-node]`;
  naming the nodes' IPs with `toCIDR` does not match.
- **A host-network pod is not a Cilium endpoint**; its traffic is `host` or `remote-node`,
  so scraping one (node-exporter) is allowed by entity, not by pod labels.
- **The kubelet's health probes need no rule**, and a node can always reach the pods
  on itself; reaching pods on other nodes needs an allow.
- **An empty `ingress: [{}]` or `egress: [{}]` rule** selects no peers but switches
  enforcement on for that direction, which is how the baseline denies everything.

## Stateful services: one writer

Services whose state is one directory (postgres, mosquitto, homeassistant,
zwave-js, ...) must never run two pods at once: their Deployment sets
`strategy: { type: Recreate }`, because the default RollingUpdate starts the new pod before
stopping the old one. `bin/k8s-lint` fails a Deployment that writes to a PersistentVolumeClaim
and does not. Take a restore point of the share before risky changes with
`bin/nas-snapshot create <label>`.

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
(proved with a non-root transcode on all three nodes). Each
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
API server by `k3s_node_loss_toleration_seconds`), so a singleton on a dead node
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
                        # entrypoint
bin/k8s-netpol-check    # live: the network policy matrix, from real pods
```
