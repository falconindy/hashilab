# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This repo manages a homelab built around **Vault** (SSH CA + secrets), with the workloads on k3s (`k8s/`, Flux). Ansible configures the underlying OS and deploys Vault and k3s. Nomad and Consul are retired; the `nomad0-2` host names are historical.

Cluster topology: three servers (`nomad0-2.m.falconindy.com`) running in `dc1` act as Vault servers and k3s servers, plus a bastion node in `dc2`.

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
ansible-playbook site.yml -i inventory/hosts.yml --tags vault       # single role
ansible-playbook site.yml -i inventory/hosts.yml -l nomad0.m.falconindy.com  # single host
```

Available tags match role names: `trust`, `base`, `firewall`, `systemd`, `vault`, `k3s`, `node_exporter`, `vault_acme`, `synology`. The `trust` role (the Vault SSH client CA) is OS-agnostic and runs on every host; `base` (apt packages, editor, clusterdata NFS mount, and on nomad0-2 the `vg_local` volume group on `sda4` that TopoLVM serves local volumes from, which it refuses to build on any device that is not a free LVM physical volume, and a timer that publishes each SSD's SMART data to node-exporter as `smartmon_*`, with the `Smart*` alerts in `k8s/platform/observability/prometheus.yaml`) is gated to Debian hosts so non-Debian nodes can take `trust` without it.

The Synology NAS (`nasty.m.falconindy.com`) is not Debian, so `site.yml` splits into two plays: `Deploy All` (`hosts: all:!synology`) for the Debian fleet, and `Deploy Synology` (`hosts: synology`) running the thin `synology` role — which only installs the `clusterdata` snapshot script; everything else on the NAS stays out of band. Connection identity for the NAS lives in `inventory/group_vars/synology.yml` (SSH as `nasty` + sudo, since DSM forbids root SSH).

## Architecture

### Service discovery and DNS

The LAN resolver is **CoreDNS as a host service** on each dc1 node (`roles/coredns`, enabled by `coredns_host_enabled` in `inventory/group_vars/dc1.yml`, with `firewall_dns_forwarder` opening port 53 to the trusted subnets), listening on the node's LAN address and loopback. It serves three zones: `i.falconindy.com` is answered statically (every one-label name, and the apex, is the k3s ingress at `10.0.100.200`; anything deeper is NXDOMAIN); `m.falconindy.com` is the machines by name (`<host>.m.falconindy.com`, from the inventory; these are also the inventory's host names), and `vault.i.falconindy.com` is the three Vault servers; everything else goes to AdGuard on k3s (the node's own NodePort on loopback), falling back to public DoT resolvers. The template is `os/etc/coredns/Corefile.j2`, and CoreDNS reloads it on change.

There is no `systemd-resolved` (it is masked): every host has a static `/etc/resolv.conf` (`roles/systemd/tasks/static_resolver.yml`). A node lists its own CoreDNS first, then the other nodes' (written by the `coredns` role once the service answers); the bastion, which has no CoreDNS, lists the three nodes and `1.1.1.1` last. k3s hands the kubelet its own `/etc/rancher/k3s/resolv.conf` (the nodes' addresses, `roles/k3s`) so the cluster CoreDNS has a real upstream rather than a loopback. Pods get the same names from `k8s/platform/coredns-custom`.

### Ingress

The **internal Traefik** runs on k3s (`k8s/platform/traefik-internal`, two replicas) at MetalLB `10.0.100.200`. Routes are `IngressRoute` CRDs, one per app, answering `<app>.i.falconindy.com`. TLS is a cert-manager Let's Encrypt wildcard for `*.i.falconindy.com` (`i-wildcard.yaml`, DNS-01), shared by both replicas through the default `TLSStore`, with strict SNI so a name without a certificate is refused. The `internal-only` middleware (`config.yaml`) restricts access to loopback, the k3s pod network and the `10.0.1.0/24` and `10.0.100.0/24` LANs — deliberately not `10.0.20.0/24`, the local-only (no-internet) device VLAN.

The **public edge** (Home Assistant, immich, pocket-id on `*.falconindy.com`) is a separate Traefik on k3s, `k8s/platform/ingress-public`, reached at MetalLB `10.0.100.201:8443` by the router's port-forward; every public route goes straight to the app's pod Service.

To expose a new service, add an `IngressRoute` for `<name>.i.falconindy.com` next to its workload (see `k8s/apps/grafana/route.yaml`).

### Host firewall

The `firewall` role (Debian hosts) manages an nftables ruleset rendered from `os/etc/nftables.conf.j2`. It owns only `table inet homelab`, never `flush ruleset`, because Tailscale and k3s keep their own tables; a `nftables.service` drop-in scopes `ExecStop` to that table for the same reason. It filters the INPUT hook only: pod and container traffic goes through the forward hook, which it doesn't touch. Port rules turn on by inventory group (Vault), with host-network workload ports (esphome) in `firewall_job_ports` (`inventory/group_vars/dc1.yml`, `dc2.yml`). `10.0.20.0/24`, the local-only device VLAN, is deliberately not a trusted subnet. `firewall_enforce` (default `true`: policy drop, unmatched traffic logged as `nft-drop:`) can be set `false` in a host's host_vars for audit mode (policy accept, unmatched traffic logged as `nft-would-drop:`, read with `journalctl -k --grep nft-would-drop`), e.g. to vet a new host first. Every apply first snapshots the live table (to `/run/nftables-homelab.rollback`), then arms a rollback timer that reloads that snapshot, and copies it over `/etc/nftables.conf` so a reboot can't bring the bad rules back, unless a fresh, non-multiplexed SSH connection from the controller gets through and disarms it; only if the snapshot won't load does it fall back to deleting the table.

### TLS and the SSH CA

Vault runs no PKI: its own listener certificate is Let's Encrypt's (`roles/vault_acme`), both Traefiks use cert-manager Let's Encrypt wildcards, Omada and the registry sit behind them, the NAS has its own CA, and k3s its own. Nothing renders certificates on the hosts and no host trusts a private root.

Vault runs an **SSH client CA** on the `ssh-client-signer` mount. The `trust` role trusts its public key on every host (`/etc/ssh/trusted-user-ca-keys.pem` via a `sshd_config.d` drop-in), so `bin/vault-ssh-agent` (which logs in to OpenBao through OIDC first if need be) loads a short-lived, pocket-id-gated certificate — no static keys in `authorized_keys`. While the secrets store is migrated, the role trusts OpenBao's SSH CA (`openbao_addr`, port 8300) beside Vault's (`trust_ssh_ca_urls`), so a certificate from either logs in.

### Control-plane provisioning (OpenTofu)

The Vault control plane — the SSH client CA, OIDC login for Vault and the Kubernetes workload-identity roles — is provisioned declaratively by the OpenTofu config in `tofu/` (one module per engine under `modules/<provider>/`). Key-generating steps (root/intermediate CAs, the SSH CA) sit behind a `bootstrap` variable, default false, so routine plans can't regenerate a live CA; an already-running cluster is adopted with `tofu import` rather than a fresh apply. State can contain secrets (the OIDC client secret), so it must be kept off the repo. It lives in a Postgres on the bastion (`roles/tofu_state`) that listens on a unix socket only; run tofu through `bin/tofu-state`, which opens an SSH tunnel to that socket (the SSH login is the credential, mapped to the `tofu` role by peer auth, so there is no password and no dependency on Vault or k3s beyond your SSH cert or the break-glass key), and a nightly `pg_dump` goes to `/clusterdata/tofu-state`. Vault **policies** are also managed here: cross-cutting/human-facing ones via `tofu/policies.tf` (one resource per `tofu/policies/vault/*.hcl` file — currently just `admin`), while a policy attached by a single module — as an implementation detail of it — lives in that module's `policies/` dir and is owned by it (the `k8s-` policies in `modules/vault/k8s-wi`). See `tofu/README.md` for per-module import commands and the auth/env setup.

### Monitoring

Prometheus runs on k3s (`k8s/platform/observability/prometheus.yaml`): the scrape config and the alert rules are ConfigMaps in it, the TSDB is `/clusterdata/prometheus` on the NAS share, and a sidecar reloads it when the ConfigMaps change. Grafana (on k3s, `k8s/apps/grafana/`) reads it at `http://prometheus.observability.svc:9090`; the browser dashboard fetches `https://prometheus.i.falconindy.com`.

- **Targets.** The Vault servers are found by DNS (`vault.i.falconindy.com`); k3s targets through the Kubernetes API with Prometheus's own ServiceAccount.
- **Host metrics** come from node-exporter: a host-network DaemonSet on the k3s nodes (`k8s/platform/observability/node-exporter.yaml`, with `/var/lib/node_exporter/textfile_collector` mounted for the `*.prom` files host timers write) and, for the two hosts that are not k3s nodes, static targets (`node-exporter-external`, relabelled to `job="node-exporter"`): the bastion runs the Debian package (`roles/node_exporter`) and the NAS its own exporter.
- **Grafana** single sign-on (pocket-id) is declared in its Deployment as `GF_AUTH_GENERIC_OAUTH_*`, the client secret coming from Vault. The repo's own dashboards are `grafana/dashboards/*.json`, deployed by `bin/deploy-grafana-dashboards`; TeslaMate's are pushed from its own repository, at a git reference (by default the release of the `teslamate` image), by `bin/teslamate-dashboards`.
- **CloudNativePG** databases (`immich-db`, and any later `Cluster`) are scraped by the `cnpg` job (pods with a `cnpg.io/cluster` label, port 9187; each cluster's own policy has to admit Prometheus there) and the operator by `cnpg-operator`. The `cnpg` alert group watches synchronous-standby loss (which blocks every commit), standby count, replication lag, WAL archiving, volume space and node spread; `grafana/dashboards/cloudnative-pg.json` is the upstream dashboard. Backup age is not alerted: the Barman Cloud plugin leaves the in-tree backup metrics at 0.
- **Certificate expiry.** A Blackbox Exporter (a container in the Prometheus pod) probes TLS endpoints on `vault` (each server, found by DNS — probing checks the cert Vault is actually serving, so a vault-agent render whose reload didn't take still alerts) and the Omada Controller; those feed one `ProbedCertExpiringSoon` alert. Traefik's own certs come from its `traefik_tls_certs_not_after` metric (labelled by `serial`; replaced serials linger until restart, so take `max by (instance)`): the public `*.falconindy.com` wildcard alerts via `PublicWildcardCertExpiringSoon`.

### Dashboard

`www/homelabdash/` is a static single-page app. Its tiles come from the cluster: every `IngressRoute` carrying the annotation `lab.home/dashboard: "true"` is a tile (name, address and `.i.falconindy.com` link from the route's own host), listed every 30 s through a read-only proxy that the same nginx pod serves under `/k8s/` (`k8s/apps/static-www`: a loopback-only `kubectl proxy` sidecar whose ServiceAccount may only _list_ IngressRoutes; the browser cannot call the API server itself). Optional annotations: `lab.home/dashboard-uri` (open the tile at a path), `-workload` (the Deployment, when it is not named like the route's Service). **To give a service a tile, annotate its route.** Health comes from Prometheus: a tile by its Deployment's available against desired replicas; a tile with no answer shows UNKNOWN, never healthy. A second "Infrastructure" tab polls Prometheus (`/api/v1/query`, timer-based like the alert banner) for server uptime (`node_boot_time_seconds`) and TLS certificate expiration by cert type — Vault and Omada Controller (`probe_ssl_earliest_cert_expiry`, filtered by the blackbox `job` label), and Traefik's two wildcards (`traefik_tls_certs_not_after` — the public `*.falconindy.com` one and the k3s Traefik's cert-manager-issued `*.i.falconindy.com` one, which warns below cert-manager's 30-day renewal point). The same tab's "HashiCorp Versions" section shows Vault's running version against the latest OSS release, read directly by the browser rather than via Prometheus (Vault exports no version metric): Vault's unauthenticated `/v1/sys/health` (through `vault.i.falconindy.com`, the one name its Let's Encrypt certificate carries, so one server answers and a mismatch during a rolling upgrade does not show; allowed by a static `Access-Control-Allow-Origin` in the HTTPS listener's `custom_response_headers` in `vault.hcl.j2` — not `sys/config/cors`, which only takes effect on the active node), and `api.releases.hashicorp.com` (`license_class=oss`, refreshed hourly). Nodes disagreeing on a version ("drift") is flagged above simply trailing the latest release, since the roles install unpinned via apt. Deployed by running `bin/deploy-www`, which rsyncs to `/clusterdata/www/` (requires the mount to be present).

### Utility scripts

| Script                          | Purpose                                                                                                                                                                                                                                    |
| ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `bin/cfctl`                     | Manage Cloudflare CNAME records tagged `#managed`; fetches API key + zone ID from Vault KV (`kv/cli/cfctl`)                                                                                                                                |
| `bin/vault-ssh-agent`           | Mint an OpenBao-signed cert (`BAO_ADDR`, port 8300 by default) and load it into ssh-agent so `ssh`/`ansible-playbook` authenticate with it (drives Ansible keylessly)                                                                      |
| `bin/tofu-state`                | Run `tofu` (in `tofu/`) with its state backend reachable: opens an SSH tunnel to the bastion's Postgres socket, runs `tofu "$@"`, closes the tunnel (e.g. `bin/tofu-state plan`)                                                           |
| `bin/deploy-www`                | Rsync `www/` to `/clusterdata/www/`                                                                                                                                                                                                        |
| `bin/deploy-grafana-dashboards` | Rsync `grafana/dashboards/*.json` to `/clusterdata/grafana/dashboards/`; Grafana file-provisions and hot-reloads them                                                                                                                      |
| `bin/teslamate-dashboards`      | Push TeslaMate's Grafana dashboards, from a git reference of its repository (default: the `teslamate` image's release), to Grafana through its API; `--dry-run` first. Token from `GRAFANA_API_TOKEN` or Vault `kv/cli/grafana-dashboards` |
| `bin/k8s-lint`                  | Static checks on `k8s/` for the conventions in `k8s/README.md` (Recreate on writable state, no pod hostPath, PV/PVC pairing, Pod Security labels); needs no cluster                                                                        |
| `bin/k8s-netpol-check`          | Live check of the network policy baseline and the allow patterns, from throwaway pods; run after changing the baseline or Cilium                                                                                                           |
| `bin/nas-snapshot`              | Take, list and prune read-only Btrfs snapshots of the `clusterdata` share; take one before risky changes to stateful services                                                                                                              |
| `bin/flux-units`                | Regenerate `k8s/platform/flux/units.yaml`, one Flux Kustomization per directory under `k8s/platform/` and `k8s/apps/`                                                                                                                      |
| `bin/helm-crds`                 | Keep the CRDs of Helm charts current                                                                                                                                                                                                       |
| `bin/registryctl`               | List repositories and tags in the private registry, delete tags and repos                                                                                                                                                                  |
| `bin/geofence-build`            | Build, test and push the geofence image and print the digest to pin                                                                                                                                                                        |
| `bin/tofu-secrets`              | Generate `tofu/secrets.auto.tfvars` from the pocket-id OIDC client credentials in Vault                                                                                                                                                    |
| `bin/gen-ha-acurite`            | Regenerate Home Assistant's `package_acurite.yaml` from the device list in the script                                                                                                                                                      |
| `bin/renovate-rebase-all`       | Tick the "rebase all open PRs" checkbox on Renovate's Dependency Dashboard issue via `gh`, so Renovate rebases every open PR it owns                                                                                                       |

### Renovate

`renovate.json` uses Renovate's `kubernetes` manager for the images in `k8s/`, plus custom regex managers for the `HelmChart` versions in `k8s/`, the k3s and Cilium versions in `roles/k3s/defaults/main.yml`, and the Omada controller image in `roles/omada_controller/defaults/main.yml`. Our own images in the private registry are skipped (Renovate can't reach it). Major version bumps are disabled for `postgres` and `linuxserver/deluge`, and Jackett is batched to one PR a week.
