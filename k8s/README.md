# k8s/ — manifests for the k3s cluster

The plan is in `K3S_MIGRATION.md`. These are the conventions every manifest here
follows, so each phase doesn't reinvent them.

## Layout and applying

One file or directory per app. Until `kubectl` works from the laptop (Phase 0,
item 0.10), apply through a server:

```bash
ssh nomad0.node.home k3s kubectl apply -f - < k8s/<app>.yaml
```

Always `--dry-run=server` first. Files that need CRDs from a chart (Traefik
`IngressRoute`, cert-manager `Certificate`) are applied after that chart.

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

## Storage

State lives on the NAS share, mounted at `/clusterdata` on every server. Use a
`hostPath` to the same `/clusterdata/<service>` directory the Nomad job binds: it is
the identical bind-mount model, needs no per-pod NFS mount, and keeps host-level
ownership exactly as it is today.

```yaml
volumes:
  - name: data
    hostPath:
      path: /clusterdata/<service>
      type: Directory
```

The share is an autofs mount, so the first access mounts it. Match the user the
Nomad job runs as with `securityContext.runAsUser`/`runAsGroup` (for example
`999:999` for postgres). `fsGroup` has no effect on a `hostPath`.

A `hostPath` ties the pod to nodes that mount the share, which is all three servers
and not the bastion (it is not in the cluster, by decision 9).

## Stateful services: one writer, ever

Services whose state is one directory (postgres, mosquitto, homeassistant,
zwave-js, ...) must never run on both schedulers. Commit their Deployment with
`replicas: 0` and move them with the fenced handoff, which stops and verifies the
old side before starting the new one and is its own rollback:

```bash
bin/nas-snapshot create pre-<service>                     # instant restore point
bin/k8s-handoff to-k3s   <nomad-job> <namespace>/<deployment> --dry-run
bin/k8s-handoff to-k3s   <nomad-job> <namespace>/<deployment> --snapshot
bin/k8s-handoff to-nomad <nomad-job> <namespace>/<deployment>   # rollback
```

The Nomad job is stopped, never purged, until the clique has soaked.

## Open

- **Device exposure** (`/dev/dri` for Quicksync, the USB serial devices for Z-Wave
  and the radio): a generic device plugin versus a privileged `hostPath`. Decide
  when the first GPU or USB service moves (Phase 2 for `jellyfin`).
