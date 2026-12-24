# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This repo manages a homelab built around **OpenBao** (the Vault fork: SSH CA + secrets), with the workloads on k3s (`k8s/`, Flux). Ansible configures the underlying OS and deploys OpenBao and k3s. HashiCorp Vault was retired in 2026-12; the `vault` names that remain are the API-compatible tooling (the `vault` Terraform provider, the Vault Secrets Operator, `vault.i.falconindy.com`). Nomad and Consul are retired; the `nomad0-2` host names are historical.

Cluster topology: three servers (`nomad0-2.m.falconindy.com`) running in `dc1` act as OpenBao servers and k3s servers, plus a bastion node in `dc2`.

## Formatting and pre-commit

Pre-commit hooks run on every commit (see `.pre-commit-config.yaml`):

- `tofu fmt` — formats the OpenTofu config under `tofu/`
- `ruff format` — formats Python scripts in `bin/`
- `prettier` — formats everything else (JS, HTML, JSON, YAML, Markdown)
- `ansible-lint` — lints Ansible playbooks and roles

Run them manually:

```bash
pre-commit run --all-files        # run all hooks
tofu fmt -recursive tofu          # format the tofu config
ruff format bin/<script>.py       # format a single script
```

## Ansible

Ansible connects as `root` (`remote_user` in `ansible.cfg`) using an OpenBao-signed
SSH certificate, not a static key. Load one into your ssh-agent first:

```bash
bin/vault-ssh-agent           # logs in to OpenBao via OIDC (passkey) if needed, signs a root cert, loads it into the agent
```

Then run as usual:

```bash
ansible-playbook site.yml -i inventory/hosts.yml                    # full run
ansible-playbook site.yml -i inventory/hosts.yml --tags openbao     # single role
ansible-playbook site.yml -i inventory/hosts.yml -l nomad0.m.falconindy.com  # single host
```

Available tags match role names: `trust`, `base`, `firewall`, `systemd`, `openbao`, `k3s`, `node_exporter`, `vault_acme`, `synology`. The `trust` role (the OpenBao SSH client CA) is OS-agnostic and runs on every host; `base` (apt packages, editor, clusterdata NFS mount, and on nomad0-2 the `vg_local` volume group on `sda4` that TopoLVM serves local volumes from, which it refuses to build on any device that is not a free LVM physical volume, and a timer that publishes each SSD's SMART data to node-exporter as `smartmon_*`, with the `Smart*` alerts in `k8s/platform/observability/prometheus.yaml`) is gated to Debian hosts so non-Debian nodes can take `trust` without it.

The Synology NAS (`nasty.m.falconindy.com`) is not Debian, so `site.yml` splits into two plays: `Deploy All` (`hosts: all:!synology`) for the Debian fleet, and `Deploy Synology` (`hosts: synology`) running the thin `synology` role — which only installs the `clusterdata` snapshot script; everything else on the NAS stays out of band. Connection identity for the NAS lives in `inventory/group_vars/synology.yml` (SSH as `nasty` + sudo, since DSM forbids root SSH).

## Architecture

### Service discovery and DNS

The LAN resolver is **CoreDNS as a host service** on each dc1 node (`roles/coredns`, enabled by `coredns_host_enabled` in `inventory/group_vars/dc1.yml`, with `firewall_dns_forwarder` opening port 53 to the trusted subnets), listening on the node's LAN address and loopback. It serves four zones: `i.falconindy.com` is answered statically (every one-label name, and the apex, is the k3s ingress at `10.0.100.200`; anything deeper is NXDOMAIN); `m.falconindy.com` is the machines by name (`<host>.m.falconindy.com`, from the inventory; these are also the inventory's host names), and `vault.i.falconindy.com` and `k8s.i.falconindy.com` are the three OpenBao servers and the three k3s API servers (the latter is the kubeconfig's server and a SAN of the API certificate); everything else goes to AdGuard on k3s (the node's own NodePort on loopback), falling back to public DoT resolvers. The template is `os/etc/coredns/Corefile.j2`, and CoreDNS reloads it on change.

There is no `systemd-resolved` (it is masked): every host has a static `/etc/resolv.conf` (`roles/systemd/tasks/static_resolver.yml`). A node lists its own CoreDNS first, then the other nodes' (written by the `coredns` role once the service answers); the bastion, which has no CoreDNS, lists the three nodes and `1.1.1.1` last. k3s hands the kubelet its own `/etc/rancher/k3s/resolv.conf` (the nodes' addresses, `roles/k3s`) so the cluster CoreDNS has a real upstream rather than a loopback. Pods get the same names from `k8s/platform/coredns-custom`.

### Ingress

The **internal Traefik** runs on k3s (`k8s/platform/traefik-internal`, two replicas) at MetalLB `10.0.100.200`. Routes are `IngressRoute` CRDs, one per app, answering `<app>.i.falconindy.com`. TLS is a cert-manager Let's Encrypt wildcard for `*.i.falconindy.com` (`i-wildcard.yaml`, DNS-01), shared by both replicas through the default `TLSStore`, with strict SNI so a name without a certificate is refused. The `internal-only` middleware (`config.yaml`) restricts access to loopback, the k3s pod network and the `10.0.1.0/24` and `10.0.100.0/24` LANs — deliberately not `10.0.20.0/24`, the local-only (no-internet) device VLAN.

The **public edge** (Home Assistant, immich, pocket-id on `*.falconindy.com`) is a separate Traefik on k3s, `k8s/platform/ingress-public`, reached at MetalLB `10.0.100.201:8443` by the router's port-forward; every public route goes straight to the app's pod Service.

To expose a new service, add an `IngressRoute` for `<name>.i.falconindy.com` next to its workload (see `k8s/apps/grafana/route.yaml`), and let Traefik reach it: add the workload's namespace and pod port to `k8s/platform/traefik-internal/policy.yaml` (the Traefik pods are under the default-deny baseline, so a route whose backend is not listed times out; `bin/k8s-lint` fails until it is).

### Host firewall

The `firewall` role (Debian hosts) manages an nftables ruleset rendered from `os/etc/nftables.conf.j2`. It owns only `table inet homelab`, never `flush ruleset`, because Tailscale and k3s keep their own tables; a `nftables.service` drop-in scopes `ExecStop` to that table for the same reason. It filters the INPUT hook only: pod and container traffic goes through the forward hook, which it doesn't touch. Port rules turn on by inventory group (`openbao_servers`, ports from `openbao_api_port` and `openbao_cluster_port` in `inventory/group_vars/all.yml`), with host-network workload ports (esphome) in `firewall_job_ports` (`inventory/group_vars/dc1.yml`, `dc2.yml`). `10.0.20.0/24`, the local-only device VLAN, is deliberately not a trusted subnet. `firewall_enforce` (default `true`: policy drop, unmatched traffic logged as `nft-drop:`) can be set `false` in a host's host_vars for audit mode (policy accept, unmatched traffic logged as `nft-would-drop:`, read with `journalctl -k --grep nft-would-drop`), e.g. to vet a new host first. Every apply first snapshots the live table (to `/run/nftables-homelab.rollback`), then arms a rollback timer that reloads that snapshot, and copies it over `/etc/nftables.conf` so a reboot can't bring the bad rules back, unless a fresh, non-multiplexed SSH connection from the controller gets through and disarms it; only if the snapshot won't load does it fall back to deleting the table.

### The secrets store (OpenBao)

OpenBao (`roles/openbao`, 2.x from the upstream `.deb`) runs on nomad0-2 on API port 8200 and cluster port 8201, with integrated raft storage in `/opt/openbao/data`. It **unseals itself** with a static key (`seal "static"`) that is sealed to each node's TPM (`systemd-creds`, PCR 7) in `/etc/openbao/unseal.cred` and loaded by the unit; the plain key and the init output are kept offline only (RUNBOOK.md, "Regenerate an OpenBao root token", and its unseal-key note). Config and package changes are **not** restarted in place: the play reports them, and you restart one node at a time, standbys first, checking `bao operator raft list-peers` between. A nightly raft snapshot (`k8s/platform/openbao-snapshot`, 03:27) goes to `/clusterdata/openbao-snapshots`, alerted on by `K3sOpenBaoSnapshotStale`. Pods get their secrets through the Vault Secrets Operator's `openbao` connection and the `jwt-k8s` method (`k8s/README.md`, "Secrets from OpenBao"). The Ansible controller reads secrets with `lookup('community.hashi_vault.vault_kv2_get', …, url=openbao_addr)` using `~/.vault-token`, the file `bao login` writes.

### Image distribution

Images are pinned `name:tag@sha256:<digest>` (Renovate's `docker:pinDigests` keeps the digests moving). k3s runs its **embedded registry** (Spegel, `embedded-registry` in `os/etc/rancher/k3s/config.yaml.j2`): the nodes share images with each other for the registries listed in `k3s_embedded_registry_mirrors` (`roles/k3s/defaults/main.yml`, rendered to `/etc/rancher/k3s/registries.yaml`), so a rescheduled pod pulls from a peer, not Docker Hub, and falls back to upstream if no peer has the image. It needs TCP 5001 (peer-to-peer) and 6443 between the servers, both opened by the `firewall` role. The private registry (`registry.i.falconindy.com`) is not mirrored, since it runs on the cluster itself.

Three things keep the pins honest. `bin/k8s-lint` covers our own manifests. A Helm chart's images are pinned in its values, as `tag: "<tag>@sha256:<digest>"` under a `# renovate: datasource=docker depName=<image>` comment (Renovate's custom manager in `renovate.json` bumps tag and digest together with the chart, in one PR per chart); Renovate can't know which images a chart deploys, so `bin/helm-image-check` renders every chart with its own values and fails on any image it renders without a digest (flags and env vars included) or on a pin the chart no longer renders. And `k8s/platform/image-policy` is a `ValidatingAdmissionPolicy` that warns when any pod, whoever created it, is admitted with an unpinned image; it **denies** pod creation with an unpinned image (`Deny, Audit`), outside `kube-system` and `flux-system`, which stay exempt so Flux can always start; break-glass is deleting the binding (RUNBOOK.md, "Pods refused for an unpinned image"). Cilium and TopoLVM ship their images pinned, and Renovate pins `platform/flux/gotk-components.yaml` (a Flux upgrade regenerates it, dropping the pins until Renovate's next pin PR).

### TLS and the SSH CA

OpenBao runs no PKI: its own listener certificate is Let's Encrypt's (`roles/vault_acme`: the bastion obtains it and pushes it over SSH to `/etc/openbao/tls` on each server, owned by the `openbao` group), both Traefiks use cert-manager Let's Encrypt wildcards, Omada and the registry sit behind them, the NAS has its own CA, and k3s its own. Nothing renders certificates on the hosts and no host trusts a private root.

OpenBao runs an **SSH client CA** on the `ssh-client-signer` mount. The `trust` role trusts its public key on every host (`/etc/ssh/trusted-user-ca-keys.pem` via a `sshd_config.d` drop-in), so `bin/vault-ssh-agent` (which logs in to OpenBao through OIDC first if need be) loads a short-lived, pocket-id-gated certificate — no static keys in `authorized_keys`. The role fetches the key from `openbao_addr` (port 8200; `trust_ssh_ca_urls` is a list, so a second CA can be trusted beside it during a migration).

### Control-plane provisioning (OpenTofu)

The OpenBao control plane — the SSH client CA, OIDC login and the Kubernetes workload-identity roles — is provisioned declaratively by the OpenTofu config in `tofu/` (one module per engine under `modules/<provider>/`). Key-generating steps (root/intermediate CAs, the SSH CA) sit behind a `bootstrap` variable, default false, so routine plans can't regenerate a live CA (the CA resource also has `prevent_destroy`); an already-running cluster is adopted with `tofu import` rather than a fresh apply. The state is the single `default` workspace, and the CA is not tracked in it (it was `state rm`'d after being minted), so a plain `bin/tofu-state plan` is the normal run (`tofu/README.md`, "Workspace"). State can contain secrets (the OIDC client secret), so it must be kept off the repo. It lives in a Postgres on the bastion (`roles/tofu_state`) that listens on a unix socket only; run tofu through `bin/tofu-state`, which opens an SSH tunnel to that socket (the SSH login is the credential, mapped to the `tofu` role by peer auth, so there is no password and no dependency on OpenBao or k3s beyond your SSH cert or the break-glass key), and a nightly `pg_dump` goes to `/clusterdata/tofu-state`. OpenBao **policies** are also managed here: cross-cutting/human-facing ones via `tofu/policies.tf` (one resource per `tofu/policies/vault/*.hcl` file — currently just `admin`), while a policy attached by a single module — as an implementation detail of it — lives in that module's `policies/` dir and is owned by it (the `k8s-` policies in `modules/vault/k8s-wi`). See `tofu/README.md` for per-module import commands and the auth/env setup.

### Monitoring

Prometheus runs on k3s (`k8s/platform/observability/prometheus.yaml`): the scrape config and the alert rules are ConfigMaps in it, the TSDB is `/clusterdata/prometheus` on the NAS share, and a sidecar reloads it when the ConfigMaps change. Grafana (on k3s, `k8s/apps/grafana/`) reads it at `http://prometheus.observability.svc:9090`; the browser dashboard fetches `https://prometheus.i.falconindy.com`.

- **Targets.** The OpenBao servers (job `openbao`, port 8200, no token: the listener's `unauthenticated_metrics_access`) are found by DNS (`vault.i.falconindy.com`) and export Vault's `vault_*` metric names, which the `OpenBao*` alerts use; k3s targets through the Kubernetes API with Prometheus's own ServiceAccount.
- **Host metrics** come from node-exporter: a host-network DaemonSet on the k3s nodes (`k8s/platform/observability-agents/node-exporter.yaml`, with `/var/lib/node_exporter/textfile_collector` mounted for the `*.prom` files host timers write) and, for the two hosts that are not k3s nodes, static targets (`node-exporter-external`, relabelled to `job="node-exporter"`): the bastion runs the Debian package (`roles/node_exporter`) and the NAS its own exporter.
- **Grafana** single sign-on (pocket-id) is declared in its Deployment as `GF_AUTH_GENERIC_OAUTH_*`, the client secret coming from OpenBao. The repo's own dashboards are `k8s/apps/grafana/dashboards/*.json`, a ConfigMap Flux deploys (list a new one in that directory's `kustomization.yaml`); TeslaMate's are pushed from its own repository, at a git reference (by default the release of the `teslamate` image), by `bin/teslamate-dashboards`.
- **CloudNativePG** databases (`immich-db`, and any later `Cluster`) are scraped by the `cnpg` job (pods with a `cnpg.io/cluster` label, port 9187; each cluster's own policy has to admit Prometheus there) and the operator by `cnpg-operator`. The `cnpg` alert group watches synchronous-standby loss (which blocks every commit), standby count, replication lag, WAL archiving, volume space and node spread; `k8s/apps/grafana/dashboards/cloudnative-pg.json` is the upstream dashboard. Backup age is not alerted: the Barman Cloud plugin leaves the in-tree backup metrics at 0.
- **Certificate expiry.** A Blackbox Exporter (a container in the Prometheus pod) probes TLS endpoints on `openbao` (each server, found by DNS — probing checks the cert it is actually serving, so a push whose reload didn't take still alerts) and the Omada Controller; those feed one `ProbedCertExpiringSoon` alert. Traefik's own certs come from its `traefik_tls_certs_not_after` metric (labelled by `serial`; replaced serials linger until restart, so take `max by (instance)`): the public `*.falconindy.com` wildcard alerts via `PublicWildcardCertExpiringSoon`.

### Dashboard

`www/homelabdash/` is a static single-page app. Its tiles come from the cluster: every `IngressRoute` carrying the annotation `lab.home/dashboard: "true"` is a tile (name, address and `.i.falconindy.com` link from the route's own host), listed every 30 s through a read-only proxy that the same nginx pod serves under `/k8s/` (`k8s/apps/static-www`: a loopback-only `kubectl proxy` sidecar whose ServiceAccount may only _list_ IngressRoutes; the browser cannot call the API server itself). Optional annotations: `lab.home/dashboard-uri` (open the tile at a path), `-workload` (the Deployment, when it is not named like the route's Service). **To give a service a tile, annotate its route.** Health comes from Prometheus: a tile by its Deployment's available against desired replicas; a tile with no answer shows UNKNOWN, never healthy. A second "Infrastructure" tab polls Prometheus (`/api/v1/query`, timer-based like the alert banner) for server uptime (`node_boot_time_seconds`) and TLS certificate expiration by cert type — OpenBao and Omada Controller (`probe_ssl_earliest_cert_expiry`, filtered by the blackbox `job` label), and Traefik's two wildcards (`traefik_tls_certs_not_after` — the public `*.falconindy.com` one and the k3s Traefik's cert-manager-issued `*.i.falconindy.com` one, which warns below cert-manager's 30-day renewal point). The OpenBao certificate row reads the `openbao` probe. Deployed by running `bin/deploy-www`, which rsyncs to `/clusterdata/www/` (requires the mount to be present).

### Utility scripts

| Script                     | Purpose                                                                                                                                                                                                                                      |
| -------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `bin/cfctl`                | Manage Cloudflare CNAME records tagged `#managed`; fetches API key + zone ID from OpenBao KV (`kv/cli/cfctl`)                                                                                                                                |
| `bin/vault-ssh-agent`      | Mint an OpenBao-signed cert (`BAO_ADDR`, port 8200 by default) and load it into ssh-agent so `ssh`/`ansible-playbook` authenticate with it (drives Ansible keylessly)                                                                        |
| `bin/tofu-state`           | Run `tofu` (in `tofu/`) with its state backend reachable: opens an SSH tunnel to the bastion's Postgres socket, runs `tofu "$@"`, closes the tunnel (e.g. `bin/tofu-state plan`)                                                             |
| `bin/deploy-www`           | Rsync `www/` to `/clusterdata/www/`                                                                                                                                                                                                          |
| `bin/teslamate-dashboards` | Push TeslaMate's Grafana dashboards, from a git reference of its repository (default: the `teslamate` image's release), to Grafana through its API; `--dry-run` first. Token from `GRAFANA_API_TOKEN` or OpenBao `kv/cli/grafana-dashboards` |
| `bin/k3s-restart`          | Roll a restart of k3s across the servers one at a time (etcd leader last), waiting for each to be healthy and stopping at the first failure; `--dry-run` first                                                                               |
| `bin/k8s-lint`             | Static checks on `k8s/` for the conventions in `k8s/README.md` (Recreate on writable state, no pod hostPath, PV/PVC pairing, Pod Security labels, every route's backend allowed by the Traefik policy); needs no cluster                     |
| `bin/helm-image-check`     | Render every Helm chart with its values and fail on an image without a sha256 digest or a pin the chart no longer renders; needs `helm` and network                                                                                          |
| `bin/k8s-netpol-check`     | Live check of the network policy baseline and the allow patterns, from throwaway pods; run after changing the baseline or Cilium                                                                                                             |
| `bin/nas-snapshot`         | Take, list and prune read-only Btrfs snapshots of the `clusterdata` share; take one before risky changes to stateful services                                                                                                                |
| `bin/flux-units`           | Regenerate `k8s/platform/flux/units.yaml`, one Flux Kustomization per directory under `k8s/platform/` and `k8s/apps/`                                                                                                                        |
| `bin/helm-crds`            | Keep the CRDs of Helm charts current                                                                                                                                                                                                         |
| `bin/registryctl`          | List repositories and tags in the private registry, delete tags and repos                                                                                                                                                                    |
| `bin/geofence-build`       | Build, test and push the geofence image and print the digest to pin                                                                                                                                                                          |
| `bin/tofu-secrets`         | Generate `tofu/secrets.auto.tfvars` from the pocket-id OIDC client credentials in OpenBao                                                                                                                                                    |
| `bin/gen-ha-acurite`       | Regenerate Home Assistant's `package_acurite.yaml` from the device list in the script                                                                                                                                                        |
| `bin/renovate-rebase-all`  | Tick the "rebase all open PRs" checkbox on Renovate's Dependency Dashboard issue via `gh`, so Renovate rebases every open PR it owns                                                                                                         |

### Renovate

`renovate.json` uses Renovate's `kubernetes` manager for the images in `k8s/`, the `flux` manager for the `HelmRelease` charts in `k8s/**/helmrelease.yaml`, plus custom regex managers for the `HelmChart` versions in `k8s/` still installed by k3s, the k3s and Cilium versions in `roles/k3s/defaults/main.yml`, and the Omada controller image in `roles/omada_controller/defaults/main.yml`. Our own images in the private registry are skipped (Renovate can't reach it). Major version bumps are disabled for `postgres` and `linuxserver/deluge`, and Jackett is batched to one PR a week.
