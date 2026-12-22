# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This repo manages a homelab built on the HashiCorp stack: **Consul** (DNS + KV) and **Vault** (PKI + secrets), with the workloads on k3s (`k8s/`, Flux). Ansible configures the underlying OS and deploys the daemons. Nomad is retired.

Cluster topology: three servers (`nomad0-2.m.falconindy.com`) running in `dc1` act as Consul/Vault servers and k3s servers, plus a bastion node in `dc2`.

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

Ansible connects as `root` (`remote_user` in `ansible.cfg`) using a Vault-signed
SSH certificate, not a static key. Load one into your ssh-agent first:

```bash
vault login -method=oidc      # passkey
bin/vault-ssh-agent           # signs a root cert, loads it into the agent
```

Then run as usual:

```bash
ansible-playbook site.yml -i inventory/hosts.yml                    # full run
ansible-playbook site.yml -i inventory/hosts.yml --tags consul      # single role
ansible-playbook site.yml -i inventory/hosts.yml -l nomad0.m.falconindy.com  # single host
```

Available tags match role names: `trust`, `base`, `firewall`, `systemd`, `consul`, `vault`, `vault_agent`, `k3s`, `node_exporter`, `vault_acme`, `synology`. The `trust` role (home Root CA + Vault SSH client CA) is OS-agnostic and runs on every host; `base` (apt packages, editor, clusterdata NFS mount, and on nomad0-2 the `vg_local` volume group on `sda4` that TopoLVM serves local volumes from, which it refuses to build on any device that is not a free LVM physical volume, and a timer that publishes each SSD's SMART data to node-exporter as `smartmon_*`, with the `Smart*` alerts in `k8s/platform/observability/prometheus.yaml`) is gated to Debian hosts so non-Debian nodes can take `trust` without it.

The Synology NAS (`nasty.m.falconindy.com`) is not Debian, so `site.yml` splits into two plays: `Deploy All` (`hosts: all:!synology`) for the Debian fleet, and `Deploy Synology` (`hosts: synology`) running the thin `synology` role — which manages the NAS's Consul client `consul.hcl` plus its `home-ca.pem` trust anchor (via `synopkg restart` on change). nasty is a bare `auto_encrypt` client: it serves no HTTP/gRPC and the servers issue and rotate its RPC cert, so the only TLS material delivered to it is the static home Root CA — there's no per-node cert to provision. The Consul package itself stays managed out of band. Connection identity for the NAS lives in `inventory/group_vars/synology.yml` (SSH as `nasty` + sudo, since DSM forbids root SSH).

## Architecture

### Service discovery and DNS

Consul runs as a server cluster on `nomad0-2` and as a client on all nodes. The LAN resolver is **CoreDNS as a host service** on each dc1 node (`roles/coredns`, enabled by `coredns_host_enabled` in `inventory/group_vars/dc1.yml`, with `firewall_dns_forwarder` opening port 53 to the trusted subnets), listening on the node's LAN address and loopback. It serves three zones: `i.falconindy.com` is answered statically (every one-label name, and the apex, is the k3s ingress at `10.0.100.200`; anything deeper is NXDOMAIN); `m.falconindy.com` is the machines by name (`<host>.m.falconindy.com`, from the inventory; these are also the inventory's host names), and `vault.i.falconindy.com` is the three Vault servers; nothing resolves through Consul DNS any more (`home` and `consul` are no longer served); everything else goes to AdGuard on k3s (the node's own NodePort on loopback), falling back to public DoT resolvers. The template is `os/etc/coredns/Corefile.j2`, and CoreDNS reloads it on change.

There is no `systemd-resolved` (it is masked): every host has a static `/etc/resolv.conf` (`roles/systemd/tasks/static_resolver.yml`). A node lists its own CoreDNS first, then the other nodes' (written by the `coredns` role once the service answers); the bastion, which has no CoreDNS, lists the three nodes and `1.1.1.1` last. k3s hands the kubelet its own `/etc/rancher/k3s/resolv.conf` (the nodes' addresses, `roles/k3s`) so the cluster CoreDNS has a real upstream rather than a loopback. Pods get the same names from `k8s/platform/coredns-custom`. Consul itself is reached by address (`https://10.0.100.100:8501`; the server certificates carry the node IPs), never by name.

**Consul is frozen for new k3s work** (decision 14, `k8s/README.md` "Consul is frozen"): no new Consul tofu, intentions, `service-sync` annotations (`bin/k8s-lint` fails on any), Consul-DNS consumers, KV keys or Consul-discovered Prometheus targets.

### Ingress

The **internal Traefik** runs on k3s (`k8s/platform/traefik-internal`, two replicas) at MetalLB `10.0.100.200`. Routes are `IngressRoute` CRDs, one per app, answering `<app>.i.falconindy.com`; it has no Consul provider. TLS is a cert-manager Let's Encrypt wildcard for `*.i.falconindy.com` (`i-wildcard.yaml`, DNS-01), shared by both replicas through the default `TLSStore`, with strict SNI so a name without a certificate is refused. The `internal-only` middleware (`config.yaml`) restricts access to loopback, the Nomad bridge, the k3s pod network and the `10.0.1.0/24` and `10.0.100.0/24` LANs — deliberately not `10.0.20.0/24`, the local-only (no-internet) device VLAN. The Nomad Traefik is gone, and with it the `*.service.home` wildcard and the `traefik.enable` tag convention.

The **public edge** (Home Assistant, immich, pocket-id on `*.falconindy.com`) is a separate Traefik on k3s, `k8s/platform/ingress-public`, reached at MetalLB `10.0.100.201:8443` by the router's port-forward; it has no Consul provider and every public route goes straight to the app's pod Service. The Nomad `traefik-ingress` job and its keepalived VIP are retired (keepalived is gone from the fleet).

To expose a new service, add an `IngressRoute` for `<name>.i.falconindy.com` next to its workload (see `k8s/apps/grafana/route.yaml`).

### Host firewall

The `firewall` role (Debian hosts) manages an nftables ruleset rendered from `os/etc/nftables.conf.j2`. It owns only `table inet homelab`, never `flush ruleset`, because Tailscale and k3s keep their own tables; a `nftables.service` drop-in scopes `ExecStop` to that table for the same reason. It filters the INPUT hook only: bridge-mode job ports are DNAT'd to containers and go through the forward hook, which it doesn't touch. Port rules turn on by inventory group (Consul/Vault), with host-network job ports in `firewall_job_ports` (`inventory/group_vars/dc1.yml`, `dc2.yml`). `10.0.20.0/24`, the local-only device VLAN, is deliberately not a trusted subnet. `firewall_enforce` (default `true`: policy drop, unmatched traffic logged as `nft-drop:`) can be set `false` in a host's host_vars for audit mode (policy accept, unmatched traffic logged as `nft-would-drop:`, read with `journalctl -k --grep nft-would-drop`), e.g. to vet a new host first. Every apply first snapshots the live table (to `/run/nftables-homelab.rollback`), then arms a rollback timer that reloads that snapshot, and copies it over `/etc/nftables.conf` so a reboot can't bring the bad rules back, unless a fresh, non-multiplexed SSH connection from the controller gets through and disarms it; only if the snapshot won't load does it fall back to deleting the table.

### PKI / TLS

Vault runs three PKI secret engines:

- `pki` — self-signed root CA (`home`, 10-year TTL)
- `pki_int_internal` — intermediate CA for internal client certs (no ACME, no storage)
- `pki_int_connect` — intermediate CA for the Consul Connect mesh CA. Unlike the others, **Consul** (not tofu) generates the intermediate, has `pki` sign it, and rotates every mesh leaf cert; tofu (`modules/vault/pki_int_connect`) only reserves the mount and grants the Consul servers a keyless AppRole (`consul-connect-ca`, role_id in Vault KV `kv/consul/connect-ca`) scoped by the `consul-connect-ca` policy. Consul's server config points at it via `connect { ca_provider = "vault" }` in `server.hcl`

All nodes run **vault-agent** (AppRole auth, role ID in `/etc/vault-agent.d/agent.roleid`) which renders TLS certs for Consul and Vault itself from templates in `/etc/vault-agent.d/*.tpl`. The CA bundle is at `/etc/ssl/certs/home.pem` on every node.

Vault also runs an **SSH client CA** on the `ssh-client-signer` mount. The `trust` role trusts its public key on every host (`/etc/ssh/trusted-user-ca-keys.pem` via a `sshd_config.d` drop-in), so `vault login -method=oidc` followed by `bin/vault-ssh-agent` to load a short-lived, pocket-id-gated certificate — no static keys in `authorized_keys`.

### Control-plane provisioning (OpenTofu)

The Vault and Consul control plane — the three PKI engines above, the SSH client CA, OIDC login for Vault, the Vault→Consul secrets engine, and the **Consul ACL layer** — is provisioned declaratively by the OpenTofu config in `tofu/` (one module per engine under `modules/<provider>/`). The Consul ACL layer covers: the Vault Consul secrets engine (`modules/vault/consul`, break-glass management tokens via `bin/supercow`); the baseline ACL identities (`modules/consul/acl` — the `anonymous`-token policy attachment plus the three non-expiring daemon tokens `consul-agent`/`consul-config-services`/`vault-registration`, each stashed in Vault KV `kv/consul/tokens/*` for the Ansible roles). Key-generating steps (root/intermediate CAs, the SSH CA) sit behind a `bootstrap` variable, default false, so routine plans can't regenerate a live CA; an already-running cluster is adopted with `tofu import` rather than a fresh apply. State can contain secrets (the Vault-Consul engine management token, the Consul daemon tokens), so it must be kept off the repo. It lives in a Postgres on the bastion (`roles/tofu_state`) that listens on a unix socket only; run tofu through `bin/tofu-state`, which opens an SSH tunnel to that socket (the SSH login is the credential, mapped to the `tofu` role by peer auth, so there is no password and no dependency on Vault, Consul or k3s beyond your SSH cert or the break-glass key), and a nightly `pg_dump` goes to `/clusterdata/tofu-state`. Vault and Consul ACL **policies** are also managed here: cross-cutting/human-facing ones via `tofu/policies.tf` (one resource per `tofu/policies/vault/*.hcl` file — currently just `admin`), while a policy attached by a single module — as an implementation detail of it — lives in that module's `policies/` dir and is owned by it (`internal-server-certs` in `modules/vault/approle`, the `anonymous`/daemon policies in `modules/consul/acl`). There's no root-level Consul policy list: Consul's admin is the built-in `global-management` (delivered via `bin/supercow`), and every other Consul policy is module-owned. The Consul-provider modules need a Consul **management** token in `CONSUL_HTTP_TOKEN`. See `tofu/README.md` for per-module import commands and the auth/env setup.

### Monitoring

Prometheus runs on k3s (`k8s/platform/observability/prometheus.yaml`: the scrape config and the alert rules are ConfigMaps in it, the TSDB is `/clusterdata/prometheus` on the NAS share, and a sidecar reloads it when the ConfigMaps change). The Vault servers are found by DNS (`vault.i.falconindy.com`), and the Consul agents' certificate probe through the Consul catalog (anonymously, so the discovery names `datacenter: global`; a Consul token is not available to k3s workloads, which is why there is no scrape of the agents' own `/v1/agent/metrics`), and k3s targets through the Kubernetes API with its own ServiceAccount. Host metrics come from node*exporter: a host-network DaemonSet on the k3s nodes (`k8s/platform/observability/node-exporter.yaml`, `/var/lib/node_exporter/textfile_collector` mounted for the `*.prom` files host timers write) and, for the two hosts that are not k3s nodes, static targets (`node-exporter-external`, relabelled to `job="node-exporter"`): the bastion runs the Debian package (`roles/node\*exporter`) and the NAS its own exporter. Grafana (on k3s, `k8s/apps/grafana/`) reads it at `http://prometheus.observability.svc:9090`; the browser dashboard fetches `https://prometheus.i.falconindy.com`. Grafana's single sign-on (pocket-id) is declared in its Deployment as `GF_AUTH_GENERIC_OAUTH\**`, the client secret coming from Vault; and TeslaMate's dashboards are pushed from its own repository, at a git reference (by default the release of the `teslamate`image), by`bin/teslamate-dashboards`. The repo's own dashboards are `grafana/dashboards/\_.json`, deployed by `bin/deploy-grafana-dashboards`. CloudNativePG databases (`immich-db`, and any later `Cluster`) are scraped by the `cnpg`job (pods with a`cnpg.io/cluster`label, port 9187; each cluster's own policy has to admit Prometheus there) and the operator by`cnpg-operator`; the `cnpg`alert group watches synchronous-standby loss (which blocks every commit), standby count, replication lag, WAL archiving, volume space and node spread, and`grafana/dashboards/cloudnative-pg.json`is the upstream dashboard. Backup age is not alerted: the Barman Cloud plugin leaves the in-tree backup metrics at 0. Its Blackbox Exporter (a container in the same pod) probes TLS endpoints for certificate expiry on`vault` (each server, discovered via Vault's own Consul registration — probing checks the cert Vault is actually serving, so a vault-agent render whose reload didn't take still alerts) and each Consul agent's HTTPS listener (`tls-expiration-consul`, job label `consul-tls`, found through the `consul`service, so the servers only). Those three feed one`ProbedCertExpiringSoon`alert.`x509-exporter` runs on k3s (`k8s/platform/observability/x509-exporter.yaml`) as a single unprivileged instance watching only the PKI mounts' CA certs, which the Vault Secrets Operator reads from Vault (`cert/ca`is public) and mounts as`/certs/trust/<mount>.pem` — no host mounts; Prometheus finds it through Kubernetes discovery (`x509-exporter`). Traefik's own certs come from its `traefik_tls_certs_not_after`metric (labelled by`serial`, and replaced serials linger until restart, so take `max by (instance)`): the public `\*.falconindy.com`wildcard alerts via`PublicWildcardCertExpiringSoon`.

### Dashboard

`www/homelabdash/` is a static single-page app. Its tiles come from the cluster: every `IngressRoute` carrying the annotation `lab.home/dashboard: "true"` is a tile (name, address and `.i.falconindy.com` link from the route's own host), listed every 30 s through a read-only proxy that the same nginx pod serves under `/k8s/` (`k8s/apps/static-www`: a loopback-only `kubectl proxy` sidecar whose ServiceAccount may only _list_ IngressRoutes; the browser cannot call the API server itself). Optional annotations: `lab.home/dashboard-uri` (open the tile at a path), `-workload` (the Deployment, when it is not named like the route's Service). **To give a service a tile, annotate its route; no Consul registration is involved.** Health comes from Prometheus: a tile by its Deployment's available against desired replicas; a tile with no answer shows UNKNOWN, never healthy. A second "Infrastructure" tab polls Prometheus (`/api/v1/query`, timer-based like the alert banner) for server uptime (`node_boot_time_seconds`) and TLS certificate expiration by cert type — Consul (`consul_agent_tls_cert_expiry`), Vault and Omada Controller (`probe_ssl_earliest_cert_expiry`, filtered by the blackbox `job` label), and Traefik's two wildcards (`traefik_tls_certs_not_after` — the public `*.falconindy.com` one and the k3s Traefik's cert-manager-issued `*.i.falconindy.com` one, which warns below cert-manager's 30-day renewal point) — plus the CA expiry of each PKI issuing mount (`pki`, `pki_int_internal`, `pki_int_connect`, also from `x509_cert_not_after`; see `k8s/platform/observability/x509-exporter.yaml`). The same tab's "HashiCorp Versions" section shows Consul's running version per node and Vault's against the latest OSS release, read directly by the browser rather than via Prometheus (Consul's `consul_version` is servers-only, Vault exports none): Consul `/v1/agent/members` (`Tags.build`), Vault's unauthenticated `/v1/sys/health` (through `vault.i.falconindy.com`, the one name its Let's Encrypt certificate carries, so one server answers and a mismatch during a rolling upgrade does not show; allowed by a static `Access-Control-Allow-Origin` in the HTTPS listener's `custom_response_headers` in `vault.hcl.j2` — not `sys/config/cors`, which only takes effect on the active node), and `api.releases.hashicorp.com` (`license_class=oss`, refreshed hourly). Nodes disagreeing on a version ("drift") is flagged above simply trailing the latest release, since the roles install unpinned via apt. Deployed by running `bin/deploy-www`, which rsyncs to `/clusterdata/www/` (requires the mount to be present).

### Utility scripts

| Script                          | Purpose                                                                                                                                                                                                                                                                         |
| ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `bin/cfctl`                     | Manage Cloudflare CNAME records tagged `#managed`; fetches API key + zone ID from Vault KV (`kv/cli/cfctl`)                                                                                                                                                                     |
| `bin/vault-ssh-agent`           | Mint a Vault-signed cert and load it into ssh-agent so `ssh`/`ansible-playbook` authenticate with it (drives Ansible keylessly)                                                                                                                                                 |
| `bin/tofu-state`                | Run `tofu` (in `tofu/`) with its state backend reachable: opens an SSH tunnel to the bastion's Postgres socket, runs `tofu "$@"`, closes the tunnel (e.g. `bin/tofu-state plan`)                                                                                                |
| `bin/supercow`                  | Break-glass into a subshell holding a Consul **management** token, minted from the Vault Consul secrets engine (`consul/creds/mgmt`), renewed to a TTL, and revoked on exit. Needed for Consul ACL administration and to seed `CONSUL_HTTP_TOKEN` for the `tofu` Consul modules |
| `bin/deploy-www`                | Rsync `www/` to `/clusterdata/www/`                                                                                                                                                                                                                                             |
| `bin/deploy-grafana-dashboards` | Rsync `grafana/dashboards/*.json` to `/clusterdata/grafana/dashboards/`; Grafana file-provisions and hot-reloads them                                                                                                                                                           |
| `bin/teslamate-dashboards`      | Push TeslaMate's Grafana dashboards, from a git reference of its repository (default: the `teslamate` image's release), to Grafana through its API; `--dry-run` first. Token from `GRAFANA_API_TOKEN` or Vault `kv/cli/grafana-dashboards`                                      |
| `bin/renovate-rebase-all`       | Tick the "rebase all open PRs" checkbox on Renovate's Dependency Dashboard issue via `gh`, so Renovate rebases every open PR it owns                                                                                                                                            |

### Renovate

`renovate.json` uses a custom regex manager to parse `image = "repo/name:tag"` lines in `jobs/*.hcl` and open PRs for updates. Major version bumps are disabled for `postgres` and `linuxserver/deluge`. LinuxServer images use a non-standard versioning scheme handled by the `versioning` regex rule.
