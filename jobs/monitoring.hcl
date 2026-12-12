job "monitoring" {
  datacenters = ["dc1"]
  type        = "service"

  ui {
    description = "Monitoring system and time series database"
    link {
      label = "Upstream"
      url   = "https://prometheus.io"
    }
    link {
      label = "GitHub"
      url   = "https://github.com/prometheus/prometheus"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/r/prom/prometheus"
    }
  }

  group "prometheus" {
    network {
      mode = "bridge"

      dns {
        servers = ["172.17.0.1"]
      }

      port "envoy_metrics" { to = 9102 }
    }

    # Blackbox is consumed only by prometheus, so it lives in the same group
    # and is reached over loopback.
    task "blackbox" {
      driver = "docker"

      config {
        image = "prom/blackbox-exporter:v0.30.0"

        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        args = [
          "--config.file", "local/blackbox.yml",
        ]
        volumes = [
          "/etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro",
        ]
      }

      resources {
        cpu    = 100
        memory = 128
      }

      template {
        data        = <<-EOF
          modules:
            tls_connect:
              prober: tcp
              timeout: 5s
              tcp:
                tls: true
        EOF
        destination = "local/blackbox.yml"
      }
    }

    # consul-exporter is consumed only by prometheus (feeds the
    # ConsulCheckCritical alert), so it lives in the same group and is
    # reached over loopback, same as blackbox above.
    task "consul-health" {
      driver = "docker"

      config {
        image = "prom/consul-exporter:v0.13.0"

        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        args = [
          "--consul.server=https://consul.service.home:8501",
          "--consul.ca-file=/etc/ssl/certs/ca-certificates.crt",
          "--web.listen-address=127.0.0.1:9107",
        ]
        volumes = [
          "/etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro",
        ]
      }

      resources {
        cpu    = 50
        memory = 64
      }
    }

    task "server" {
      driver = "docker"
      user   = "1000:2000"

      # Provisions a Consul token from this task's workload identity (injected as
      # CONSUL_TOKEN, used as the bearer_token on the `consul` scrape job below).
      # Under default_policy = "deny" the anonymous token is read-only and can't
      # hit /v1/agent/metrics (agent:read); this token carries agent:read via the
      # `prometheus` role (tofu module.consul_nomad_wi). Service discovery
      # (consul_sd_configs) still rides the anonymous catalog read.
      consul {}

      # Reads the k3s scrape token from Vault KV (the bare block is the repo's
      # convention; the nomad-workloads policy scopes this job to
      # kv/default/monitoring/*). Written by hand, once:
      #   ssh nomad0.node.home k3s kubectl -n observability get secret prometheus-token \
      #     -o jsonpath='{.data.token}' | base64 -d | vault kv put kv/default/monitoring/k3s token=-
      vault {}

      # main configuration file
      template {
        data = <<-EOF
          {{- /*
            Shared pieces for the k3s scrape jobs below (K3S_MIGRATION.md, item 0.6).
            There is no VIP in front of the three k3s API servers and Prometheus
            takes one api_server per discovery entry, so every k3s job lists all
            three: if one is down the others keep discovering, and the duplicate
            targets collapse because their final label sets are identical. The
            credential is a read-only ServiceAccount token (k8s/platform/observability/
            access.yaml) delivered from Vault below; the CA is the cluster's.
          */ -}}
          {{- define "k3s_sd_node" }}
          {{- range split "," "nomad0,nomad1,nomad2" }}
              - role: node
                api_server: https://{{ . }}.node.home:6443
                authorization: { credentials_file: /secrets/k3s-token }
                tls_config: { ca_file: /local/k3s-ca.pem }
          {{- end }}
          {{- end }}
          {{- define "k3s_sd_pod" }}
          {{- $ns := . }}
          {{- range split "," "nomad0,nomad1,nomad2" }}
              - role: pod
                api_server: https://{{ . }}.node.home:6443
                authorization: { credentials_file: /secrets/k3s-token }
                tls_config: { ca_file: /local/k3s-ca.pem }
                namespaces: { names: [{{ $ns }}] }
          {{- end }}
          {{- end }}
          {{- /* Only running pods, labelled with where they are. */ -}}
          {{- define "k3s_pod_labels" }}
                - source_labels: [__meta_kubernetes_pod_phase]
                  action: drop
                  regex: Pending|Succeeded|Failed
                - source_labels: [__meta_kubernetes_namespace]
                  target_label: namespace
                - source_labels: [__meta_kubernetes_pod_name]
                  target_label: pod
                - source_labels: [__meta_kubernetes_pod_node_name]
                  target_label: node
          {{- end }}
          global:
            scrape_interval:     15s # Scrape every 15 seconds (default 1m)
            evaluation_interval: 15s # Evaluate rules every 15 seconds (default 1m)

          rule_files:
            - /prometheus/alerts.yml

          scrape_configs:
            - job_name: nomad
              scheme: https
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [nomad-client]
              metrics_path: /v1/metrics
              params:
                format: [prometheus]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_service]
                  target_label:  job
                - source_labels: [__meta_consul_node]
                  target_label:  host

            - job_name: consul
              metrics_path: /v1/agent/metrics
              params:
                format: [prometheus]
              honor_labels: true
              scheme: https
              # /v1/agent/metrics requires agent:read; the anonymous token is
              # read-only on catalog/nodes under default_policy=deny. This is the
              # task's workload-identity Consul token (prometheus role, agent:read).
              bearer_token: {{ env "CONSUL_TOKEN" }}
              tls_config:
                server_name: consul.service.home
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  # Consul only registers a "consul" service that allows
                  # discovery of Consul servers, but makes no such arrangements
                  # for discovering *clients*. However, Nomad does this via the
                  # nomad-client service, so leverage that for scraping Consul
                  # clients. Naturally, this implicitly defines a coupling
                  # requirement that if Nomad is running on a machine, then so
                  # is Consul.
                  services: [nomad-client]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host
                - source_labels: [__address__]
                  action: replace
                  regex: ([^:]+):.*
                  replacement: $1:8501
                  target_label: __address__

            - job_name: vault
              metrics_path: /v1/sys/metrics
              scheme: https
              params:
                format: [prometheus]
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [vault]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host

            - job_name: traefik
              metrics_path: /metrics
              scheme: https
              tls_config:
                server_name: traefik.service.home
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [traefik]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host
                - source_labels: [__address__]
                  action: replace
                  regex: ([^:]+):.*
                  replacement: $1
                  target_label: __address__

            - job_name: traefik-ingress
              metrics_path: /metrics
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [traefik-ingress]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host
                # The service port (8080) is the in-mesh dashboard entrypoint and
                # isn't bound on the host; scrape the host-mapped metrics port.
                - source_labels: [__address__, __meta_consul_service_metadata_metrics_port]
                  regex: ([^:]+)(?::\d+)?;(\d+)
                  replacement: $1:$2
                  target_label: __address__

            - job_name: tls-expiration
              metrics_path: /probe
              params:
                module: [tls_connect]
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [omada-controller, vault]
              # A relabeling config that lets us scrape target through the Blackbox Exporter,
              # while labeling the resulting metrics with the probed target's URL.
              relabel_configs:
                # Set the "target" HTTP parameter to the target URL that we want to probe.
                - source_labels: [__meta_consul_address, __meta_consul_service_port]
                  target_label: __param_target
                  separator: ':'
                  replacement: $1
                # Set the "instance" label to the target URL that we want to probe.
                - source_labels: [__param_target]
                  target_label: instance
                # Vault registers one instance per server; keep the node name
                # so the dashboard can label rows by host instead of ip:port.
                - source_labels: [__meta_consul_node]
                  target_label: host
                # Don't actually scrape the target itself, but the Blackbox Exporter.
                - source_labels: [__meta_consul_service]
                  target_label: job
                - target_label: __address__
                  replacement: 127.0.0.1:9115

            # The Consul agents' own certificates, probed rather than read from the agent's
            # metrics (K3S_MIGRATION.md, Phase 4): /v1/agent/metrics needs a Consul token, which a
            # Prometheus on k3s will not have (the Consul freeze), while a TLS handshake needs
            # nothing. Every Nomad-running node runs a Consul agent, which is how the `consul` job
            # above finds them too. The probe sees the certificate the HTTPS listener serves, the
            # one a client sees, and matched the agent's own figure on all four (23.30 days).
            # ProbedCertExpiringSoon covers it with no rule of its own, and the dashboard's Consul
            # row reads this job. Not `consul`, which `up` and the agent metrics already use.
            - job_name: tls-expiration-consul
              metrics_path: /probe
              params:
                module: [tls_connect]
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [nomad-client]
              relabel_configs:
                - source_labels: [__meta_consul_address]
                  target_label: __param_target
                  replacement: $1:8501
                - source_labels: [__param_target]
                  target_label: instance
                - source_labels: [__meta_consul_node]
                  target_label: host
                - target_label: job
                  replacement: consul-tls
                - target_label: __address__
                  replacement: 127.0.0.1:9115

            # The CA expiry exporter, on k3s since Phase 4 (k8s/platform/observability/x509-exporter.yaml).
            # It was a Consul service, found by name; the pod is now found through the Kubernetes API
            # like kube-state-metrics. The dashboard and X509WatchedCertExpiringSoon read the metric
            # by its `filepath` label, which is unchanged, not by this job's name.
            - job_name: k3s-x509-exporter
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "observability" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_name, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: x509-exporter;metrics{{ template "k3s_pod_labels" }}

            - job_name: consul-health
              # consul-exporter (task "consul-health") is colocated with
              # prometheus and reached over loopback, same as blackbox below.
              # It turns per-check health state into a scrapable metric
              # (consul_health_service_status) for the ConsulCheckCritical
              # alert.
              static_configs:
                - targets: ["127.0.0.1:9107"]

            - job_name: envoy-consul
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
              relabel_configs:
                - source_labels: [__meta_consul_service]
                  action: drop
                  regex: (.+)-sidecar-proxy
                - source_labels: [__meta_envoy_cluster_name] # drop metrics for Envoy internal traffic
                  action: drop
                  regex: local_agent
                - source_labels: [__meta_envoy_cluster_name]
                  action: drop
                  regex: local_app
                - source_labels: [__meta_envoy_cluster_name]
                  action: drop
                  regex: self_admin
                - source_labels: [__meta_consul_service_metadata_envoy_metrics_port]
                  action: keep
                  regex: (.+)
                - source_labels: [__address__, __meta_consul_service_metadata_envoy_metrics_port]
                  regex: ([^:]+)(?::\d+)?;(\d+)
                  replacement: $1:$2
                  target_label: __address__
                - source_labels: [__meta_consul_node]
                  target_label:  host
                - source_labels: [__meta_consul_service]
                  regex: "(.+)"
                  replacement: $1
                  target_label: "service_name"

            - job_name: 'node-exporter'
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [node-exporter]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  instance

            - job_name: coredns
              metrics_path: /metrics
              scheme: http
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [coredns]
              relabel_configs:
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host
                - source_labels: [__address__, __meta_consul_service_metadata_coredns_metrics_port]
                  regex: ([^:]+)(?::\d+)?;(\d+)
                  replacement: $1:$2
                  target_label: __address__

            - job_name: omada
              metrics_path: /metrics
              scheme: http
              scrape_interval: 30s
              scrape_timeout: 25s
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [omada-exporter]
              relabel_configs:
                # Scrape the exporter's own metrics via the sidecar-exposed port.
                - source_labels: [__meta_consul_service_metadata_omada_metrics_port]
                  action: keep
                  regex: (.+)
                - source_labels: [__address__, __meta_consul_service_metadata_omada_metrics_port]
                  regex: ([^:]+)(?::\d+)?;(\d+)
                  replacement: $1:$2
                  target_label: __address__
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host

            # VictoriaLogs on k3s (k8s/platform/observability/victorialogs.yaml), found through the
            # Kubernetes API like kube-state-metrics. It was a Consul service until Phase 4.
            - job_name: k3s-victorialogs
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "observability" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_name, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: victorialogs;http{{ template "k3s_pod_labels" }}

            - job_name: vector
              metrics_path: /metrics
              consul_sd_configs:
                - server: consul.service.home:8501
                  scheme: https
                  services: [vector]
              relabel_configs:
                # Scrape Vector's own pipeline metrics via the sidecar-exposed port.
                - source_labels: [__meta_consul_service_metadata_vector_metrics_port]
                  action: keep
                  regex: (.+)
                - source_labels: [__address__, __meta_consul_service_metadata_vector_metrics_port]
                  regex: ([^:]+)(?::\d+)?;(\d+)
                  replacement: $1:$2
                  target_label: __address__
                - source_labels: [__meta_consul_dc]
                  target_label:  dc
                - source_labels: [__meta_consul_node]
                  target_label:  host

            # ── k3s (K3S_MIGRATION.md, item 0.6) ───────────────────────────
            # Discovered through the Kubernetes API, not Consul: the k3s
            # components are not in the catalog. Prometheus stays here on Nomad
            # on purpose, so the observer is outside what is being moved.
            # Node-level targets are reached by node address (the firewall
            # admits this bridge to those ports); pod targets by pod IP.
            - job_name: k3s-apiserver
              scheme: https
              metrics_path: /metrics
              authorization: { credentials_file: /secrets/k3s-token }
              tls_config: { ca_file: /local/k3s-ca.pem }
              kubernetes_sd_configs:{{ template "k3s_sd_node" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_node_address_InternalIP]
                  target_label: __address__
                  replacement: "$1:6443"
                - source_labels: [__meta_kubernetes_node_name]
                  target_label: node

            - job_name: k3s-kubelet
              scheme: https
              metrics_path: /metrics
              authorization: { credentials_file: /secrets/k3s-token }
              tls_config: { ca_file: /local/k3s-ca.pem }
              kubernetes_sd_configs:{{ template "k3s_sd_node" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_node_address_InternalIP]
                  target_label: __address__
                  replacement: "$1:10250"
                - source_labels: [__meta_kubernetes_node_name]
                  target_label: node

            - job_name: k3s-cadvisor
              scheme: https
              metrics_path: /metrics/cadvisor
              authorization: { credentials_file: /secrets/k3s-token }
              tls_config: { ca_file: /local/k3s-ca.pem }
              kubernetes_sd_configs:{{ template "k3s_sd_node" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_node_address_InternalIP]
                  target_label: __address__
                  replacement: "$1:10250"
                - source_labels: [__meta_kubernetes_node_name]
                  target_label: node

            # etcd's own listener (etcd-expose-metrics), plain http, read-only.
            - job_name: k3s-etcd
              scheme: http
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_node" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_node_address_InternalIP]
                  target_label: __address__
                  replacement: "$1:2381"
                - source_labels: [__meta_kubernetes_node_name]
                  target_label: node

            # Cilium agent (9962), Hubble (9965) and Envoy (9964) on every node,
            # and the operator (9963): all hostNetwork, so the pod IP is the node's.
            - job_name: k3s-cilium
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "kube-system" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: prometheus|hubble-metrics|envoy-metrics
                - source_labels: [__meta_kubernetes_pod_label_k8s_app, __meta_kubernetes_pod_label_io_cilium_app]
                  action: keep
                  regex: (cilium|cilium-envoy);|;operator
                - source_labels: [__meta_kubernetes_pod_container_port_name]
                  target_label: port{{ template "k3s_pod_labels" }}

            - job_name: k3s-coredns
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "kube-system" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_k8s_app, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: kube-dns;metrics{{ template "k3s_pod_labels" }}

            - job_name: k3s-traefik
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "traefik" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_name, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: traefik;metrics{{ template "k3s_pod_labels" }}

            - job_name: k3s-cert-manager
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "cert-manager" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: http-metrics
                - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_component]
                  target_label: component{{ template "k3s_pod_labels" }}

            # MetalLB serves metrics over https with its own certificate and
            # authorizes the bearer token (the /metrics rule in access.yaml), so
            # the token is what protects it; the self-signed cert is not verified.
            - job_name: k3s-metallb
              scheme: https
              metrics_path: /metrics
              authorization: { credentials_file: /secrets/k3s-token }
              tls_config: { insecure_skip_verify: true }
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "metallb-system" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: metricshttps
                - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_component]
                  target_label: component{{ template "k3s_pod_labels" }}

            # The Vault Secrets Operator's metrics sit behind its kube-rbac-proxy
            # (8443, https, same token authorization as MetalLB).
            - job_name: k3s-vault-secrets-operator
              scheme: https
              metrics_path: /metrics
              authorization: { credentials_file: /secrets/k3s-token }
              tls_config: { insecure_skip_verify: true }
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "vault-secrets-operator-system" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_control_plane, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: controller-manager;https{{ template "k3s_pod_labels" }}

            - job_name: k3s-kube-state-metrics
              metrics_path: /metrics
              honor_labels: true
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "observability" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_app_kubernetes_io_name, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: kube-state-metrics;http{{ template "k3s_pod_labels" }}

            - job_name: k3s-vector
              metrics_path: /metrics
              kubernetes_sd_configs:{{ template "k3s_sd_pod" "observability" }}
              relabel_configs:
                - source_labels: [__meta_kubernetes_pod_label_app, __meta_kubernetes_pod_container_port_name]
                  action: keep
                  regex: vector;metrics{{ template "k3s_pod_labels" }}
        EOF

        destination   = "local/prometheus.yml"
        change_mode   = "signal"
        change_signal = "SIGHUP"
        env           = false
      }

      # The read-only ServiceAccount token the k3s scrape jobs authenticate with
      # (k8s/platform/observability/access.yaml). No trailing newline, and it lives in
      # secrets/ (mode 0600 inside the task), mounted at /secrets. If the Vault
      # secret is missing the task waits rather than starting with an empty one.
      template {
        data          = "{{ with (secret \"kv/data/default/monitoring/k3s\").Data.data }}{{ .token }}{{ end }}"
        destination   = "secrets/k3s-token"
        change_mode   = "signal"
        change_signal = "SIGHUP"
      }

      # The k3s server CA (public), to verify the API servers and kubelets.
      template {
        data          = <<-EOF
          -----BEGIN CERTIFICATE-----
          MIIBeDCCAR2gAwIBAgIBADAKBggqhkjOPQQDAjAjMSEwHwYDVQQDDBhrM3Mtc2Vy
          dmVyLWNhQDE3OTY1MjA1NTQwHhcNMjYxMjA2MDAyOTE0WhcNMzYxMjAzMDAyOTE0
          WjAjMSEwHwYDVQQDDBhrM3Mtc2VydmVyLWNhQDE3OTY1MjA1NTQwWTATBgcqhkjO
          PQIBBggqhkjOPQMBBwNCAARkJfCgWVxnWxx0ZsY9LqqBAjXXcpfsX2SJW6ya3xGp
          sJTAqwDnpAJCwRkfC8AhVTG3kQfN7ThPtZNkWxvjhI/Ao0IwQDAOBgNVHQ8BAf8E
          BAMCAqQwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUJilmzNZ/beu8mFiONqYP
          6ISUyEQwCgYIKoZIzj0EAwIDSQAwRgIhAI6cYc91fpvWVtGi49HQ36BfJoOUGAbm
          O1JesDvBBB0UAiEAsug5wOFdR4Zkm/rNyXDgjvovQMRm4XVgxyW1dO6lrj0=
          -----END CERTIFICATE-----
        EOF
        destination   = "local/k3s-ca.pem"
        change_mode   = "signal"
        change_signal = "SIGHUP"
      }

      # Alerting rules. Uses [[ ]] delimiters (rather than the job's default
      # {{ }}) purely so Prometheus's own annotation templating syntax
      # ({{ $labels.foo }}, {{ $value }}) passes through untouched instead of
      # being consumed by Nomad's consul-template rendering.
      template {
        left_delimiter  = "[["
        right_delimiter = "]]"
        data            = <<-EOF
          groups:
            - name: hashilab
              rules:
                # --- Raft leadership: Consul, Nomad, Vault ---
                - alert: ConsulNoLeader
                  # From the anonymous consul-exporter (consul-health), not the agents' own
                  # metrics, which need a Consul token (K3S_MIGRATION.md, Phase 4).
                  expr: min(consul_raft_leader) == 0
                  for: 2m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Consul has no elected leader"
                    description: "No Consul server has reported itself as leader for at least 2 minutes."

                - alert: NomadNoLeader
                  # nomad_nomad_autopilot_healthy is only emitted by the
                  # current Nomad leader (autopilot state is leader-computed),
                  # so its absence means no leader is elected.
                  expr: absent(nomad_nomad_autopilot_healthy)
                  for: 2m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Nomad has no elected leader"
                    description: "No Nomad server has reported autopilot health (leader-only metric) for at least 2 minutes."

                - alert: VaultNoActiveNode
                  expr: max(vault_core_active) == 0 or absent(vault_core_active)
                  for: 2m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Vault has no active node"
                    description: "No Vault server has reported itself as active (unsealed leader) for at least 2 minutes."

                - alert: NomadLeaderFlapping
                  expr: sum(increase(nomad_raft_state_leader[1h])) > 3
                  labels:
                    severity: warning
                  annotations:
                    summary: "Nomad leadership is flapping"
                    description: "Nomad has elected more than 3 leaders in the last hour."

                - alert: VaultLeaderFlapping
                  expr: sum(increase(vault_raft_state_leader[1h])) > 3
                  labels:
                    severity: warning
                  annotations:
                    summary: "Vault leadership is flapping"
                    description: "Vault has elected more than 3 active nodes in the last hour."

                # --- Nomad jobs ---
                - alert: NomadJobHardDown
                  # 0 running, plus either stuck unplaceable (queued > 0, e.g.
                  # a constraint no node satisfies) or a recent failure. This
                  # still doesn't fire for a clean `job stop` or a
                  # periodic/batch job idling between runs: both leave
                  # running=0, queued=0, and no recent failed increase.
                  expr: nomad_nomad_job_summary_running == 0 and (nomad_nomad_job_summary_queued > 0 or increase(nomad_nomad_job_summary_failed[10m]) > 0)
                  for: 5m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Nomad job {{ $labels.exported_job }}/{{ $labels.task_group }} is down"
                    description: "Task group has 0 running and 0 queued allocations after recent placement failures."

                - alert: NomadAllocationsRestartingFrequently
                  # nomad_client_allocations_restart is host-level only (no
                  # job/task_group label on this Nomad version), so this
                  # points at a node, not a specific job.
                  expr: increase(nomad_client_allocations_restart_count[10m]) > 3
                  labels:
                    severity: warning
                  annotations:
                    summary: "Allocations restarting frequently on {{ $labels.host }}"
                    description: "More than 3 allocation restarts on this Nomad client in the last 10 minutes."

                # --- Consul health checks ---
                - alert: ConsulCheckCritical
                  expr: consul_health_service_status{status="critical"} == 1
                  for: 5m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Consul check critical: {{ $labels.service_name }}"
                    description: "A Consul health check has been critical for more than 5 minutes."

                # --- PKI ---
                - alert: VaultPkiIntInternalIssuanceFailing
                  expr: increase(vault_pki_int_internal_issue_failure[15m]) > 0
                  labels:
                    severity: critical
                  annotations:
                    summary: "Vault pki_int_internal certificate issuance is failing"
                    description: "At least one certificate issuance failure on the pki_int_internal mount in the last 15 minutes."

                # --- Extras: cheap wins on metrics already scraped ---
                - alert: TargetDown
                  expr: up == 0
                  for: 5m
                  labels:
                    severity: warning
                  annotations:
                    # Not every scrape job sets host (e.g. x509-exporter only
                    # sets instance), so fall back rather than print "on ".
                    summary: "Scrape target down: {{ $labels.job }} on {{ with $labels.host }}{{ . }}{{ else }}{{ $labels.instance }}{{ end }}"
                    description: "Prometheus has failed to scrape this target for more than 5 minutes."

                - alert: VaultSealed
                  expr: vault_core_unsealed == 0
                  for: 2m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Vault node sealed: {{ $labels.host }}"
                    description: "A Vault node has been sealed for more than 2 minutes."

                - alert: ProbedCertExpiringSoon
                  expr: (probe_ssl_earliest_cert_expiry - time()) < 14 * 86400
                  labels:
                    severity: warning
                  annotations:
                    summary: "{{ $labels.job }} TLS cert expiring soon: {{ $labels.instance }}"
                    description: "Certificate served by {{ $labels.job }}, probed via blackbox_exporter, expires in under 14 days."

                - alert: NomadAgentCertExpiringSoon
                  expr: nomad_agent_tls_cert_expiration_seconds < 14 * 86400
                  labels:
                    severity: warning
                  annotations:
                    summary: "Nomad agent TLS cert expiring soon: {{ $labels.host }}"
                    description: "Nomad agent cert on this node expires in under 14 days."

                - alert: X509WatchedCertExpiringSoon
                  expr: (x509_cert_not_after - time()) < 14 * 86400
                  labels:
                    severity: warning
                  annotations:
                    summary: "PKI CA cert expiring soon: {{ $labels.filepath }}"
                    description: "Root/intermediate CA cert watched by x509-exporter expires in under 14 days."

                # Each internal Traefik instance issues its own *.service.home
                # wildcard from pki_int via a ttl=100d pkiCert template
                # (jobs/traefik.hcl), which re-issues at consul-template's
                # default 0.9 lease threshold — ~10d left. Under 9d means
                # that renewal should already have happened on this instance.
                # max by serial for the same reason as the public cert below.
                - alert: InternalWildcardCertExpiringSoon
                  expr: (max by (instance, host) (traefik_tls_certs_not_after{job="traefik", cn="*.service.home"}) - time()) < 9 * 86400
                  labels:
                    severity: warning
                  annotations:
                    summary: "Internal wildcard TLS cert expiring soon on {{ $labels.host }}"
                    description: "This Traefik instance's *.service.home wildcard (pkiCert from pki_int) expires in under 9 days, i.e. Nomad's template runner should already have re-issued it and hasn't."

                # traefik-ingress requests a single static wildcard
                # (jobs/traefik-ingress.hcl).
                #
                # Traefik never deletes a replaced cert's series (labelled by
                # serial), so after an in-process renewal the old serial keeps
                # exporting its old expiry until restart — take the newest
                # serial per instance. The 10d threshold matches when Traefik
                # itself starts renewing a 45d cert (see homelabdash's
                # TRAEFIK_ACME_RENEWAL_THRESHOLD_SECONDS); 14d fired 4 days
                # before any renewal attempt.
                - alert: PublicWildcardCertExpiringSoon
                  expr: (max by (instance, host, sans) (traefik_tls_certs_not_after{job="traefik-ingress"}) - time()) < 10 * 86400
                  labels:
                    severity: warning
                  annotations:
                    summary: "Public wildcard TLS cert expiring soon: {{ $labels.sans }}"
                    description: "The falconindy.com wildcard cert (Let's Encrypt via Cloudflare DNS-01) expires in under 10 days, i.e. Traefik's renewal window has opened and it hasn't renewed."

                # --- Root filesystem space ---
                # nomad0-2 run on a ~99G root (the rest of the disk is reserved
                # for Ceph) that holds Consul/Nomad/Vault raft data, docker
                # images and Nomad allocation dirs, so a full root on a quorum
                # node is an outage, not a nuisance. node_exporter reports the
                # host's real "/" (not the container's) via --path.rootfs. The
                # avail metric already excludes ext4's reserved blocks, which is
                # the space an unprivileged daemon can actually use.
                - alert: NodeRootFilesystemLow
                  expr: (node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}) < 0.15
                  for: 15m
                  labels:
                    severity: warning
                  annotations:
                    summary: "Root filesystem low on {{ $labels.instance }}: {{ $value | humanizePercentage }} free"
                    description: "The root filesystem on {{ $labels.instance }} has had under 15% free space for 15 minutes. Look for docker image/layer buildup (docker system df), journal size, and Nomad alloc dirs."

                - alert: NodeRootFilesystemCritical
                  expr: (node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}) < 0.05
                  for: 5m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Root filesystem nearly full on {{ $labels.instance }}: {{ $value | humanizePercentage }} free"
                    description: "The root filesystem on {{ $labels.instance }} has had under 5% free space for 5 minutes; raft writes and container starts will start failing."

                # The nodes' SSDs (smartmon_*, from /usr/local/bin/smart-textfile via node-exporter's
                # textfile directory; the base role installs it). They carry the root filesystem, etcd
                # and, soon, the CloudNativePG volumes, are generic parts with no power-loss protection,
                # and two of the three expose no standard wear attribute, so these watch what they do
                # expose. The wear rule reads the drives' own vendor attribute 169, which smartctl
                # prints as Unknown_Attribute: a pre-fail value of 100 when new, threshold 10, that
                # tracks the average erase count (attribute 167) against the rated cycles (168).
                - alert: SmartDeviceUnhealthy
                  expr: smartmon_smart_healthy == 0
                  labels:
                    severity: critical
                  annotations:
                    summary: "SMART says {{ $labels.device }} on {{ $labels.instance }} is failing"
                    description: "The drive's own overall health assessment is not PASSED. Look at `smartctl -a {{ $labels.device }}` on {{ $labels.instance }}, and copy anything on it (etcd, the database volumes) before it goes."

                - alert: SmartDeviceNotRead
                  expr: smartmon_scrape_ok == 0
                  for: 30m
                  labels:
                    severity: warning
                  annotations:
                    summary: "smartctl cannot read {{ $labels.device }} on {{ $labels.instance }}"
                    description: "The SMART exporter ran but smartctl could not read the drive for 30 minutes (smartmon_smartctl_exit_status says why). The drive may have dropped off the bus."

                - alert: SmartMetricsStale
                  expr: time() - smartmon_last_run_timestamp_seconds > 3600
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "SMART data on {{ $labels.instance }} has not been refreshed for an hour"
                    description: "smart-textfile.timer on {{ $labels.instance }} should run every ten minutes. Check `systemctl status smart-textfile.service`; until it runs, the other SMART alerts there are blind."

                - alert: SmartErrorCounters
                  expr: |
                    smartmon_attr_raw_value{name=~"Reallocated_Sector_Ct|Reallocated_Event_Count|Current_Pending_Sector|Offline_Uncorrectable|Program_Fail_Count_Chip|Erase_Fail_Count_Chip|Program_Fail_Cnt_Total|Erase_Fail_Count_Total|UDMA_CRC_Error_Count"} > 0
                    or smartmon_nvme_media_errors > 0
                    or smartmon_nvme_critical_warning > 0
                  for: 15m
                  labels:
                    severity: warning
                  annotations:
                    summary: "{{ $labels.device }} on {{ $labels.instance }} reports media or link errors"
                    description: "A SMART error counter ({{ $labels.name }}) is above zero. All three drives had every one of these at zero on 2026-12-12, so this is new. Reallocated or pending sectors mean the flash is wearing out or failing; a rising UDMA_CRC_Error_Count means the cable or slot."

                - alert: SmartWearHigh
                  expr: |
                    smartmon_attr_value{id="169"} < 20
                    or smartmon_attr_value{name=~"Wear_Leveling_Count|Media_Wearout_Indicator|SSD_Life_Left|Percent_Lifetime_Remain|Remaining_Lifetime_Perc"} < 20
                    or smartmon_nvme_percentage_used > 80
                  for: 1h
                  labels:
                    severity: warning
                  annotations:
                    summary: "{{ $labels.device }} on {{ $labels.instance }} is worn: {{ $value }}"
                    description: "The drive's own remaining-life figure (or an NVMe's percentage used) has crossed the warning line, 20% remaining or 80% used. The drive's pre-fail threshold is 10. At 2026-12-12 the three drives read 99, 98 and 100, so this is a long way from happening; plan the replacement."

                # Counted as an increase so the standing totals (2, 2 and 13 on 2026-12-12) do not
                # alert forever, only a new one. Without power-loss protection the drive's write
                # cache is lost on an unclean power-off.
                - alert: SmartUnsafePowerOff
                  expr: |
                    increase(smartmon_attr_raw_value{name=~"Power-Off_Retract_Count|Unexpect_Power_Loss_Ct|Unsafe_Shutdown_Count"}[2h]) > 0
                    or increase(smartmon_nvme_unsafe_shutdowns[2h]) > 0
                  labels:
                    severity: warning
                  annotations:
                    summary: "{{ $labels.instance }} lost power or crashed without a clean shutdown"
                    description: "{{ $labels.device }} counted an unsafe power-off in the last two hours. These drives have no power-loss protection: expect etcd, the database replicas and the filesystem to run recovery on the next start, and check that Postgres and etcd came back clean."

                - alert: SmartTemperatureHigh
                  expr: smartmon_temperature_celsius > 60
                  for: 15m
                  labels:
                    severity: warning
                  annotations:
                    summary: "{{ $labels.device }} on {{ $labels.instance }} is at {{ $value }} C"
                    description: "Over 60 C for 15 minutes. SATA SSDs start throttling around 70, which would show up as the fsync stalls etcd cannot tolerate. The three drives sat at 28 to 40 on 2026-12-12."

                - alert: NodeRootFilesystemFillingUp
                  # Linear extrapolation of the last 6h. The "< 40% free" guard
                  # keeps a big fresh disk from alerting on a brief burst (an
                  # image pull), so this only fires when there's real runway
                  # shrinking, ahead of the fixed thresholds above.
                  expr: |
                    predict_linear(node_filesystem_avail_bytes{mountpoint="/"}[6h], 24 * 3600) < 0
                    and
                    (node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}) < 0.40
                  for: 1h
                  labels:
                    severity: warning
                  annotations:
                    summary: "Root filesystem on {{ $labels.instance }} projected to fill within 24h"
                    description: "At the rate of the last 6 hours, the root filesystem on {{ $labels.instance }} runs out of space in under a day."

            # k3s (K3S_MIGRATION.md, item 0.6). Written against the k3s-* scrape
            # jobs; TargetDown above already covers any single target going dark.
            - name: k3s
              rules:
                # Prometheus discovers k3s through the API servers and scrapes
                # it with a Vault-delivered token. If every API target is gone
                # (all servers down, the token revoked, discovery broken) there
                # is nothing for `up == 0` to fire on, so alert on the absence.
                - alert: K3sMetricsBlind
                  expr: absent(up{job="k3s-apiserver"} == 1)
                  for: 10m
                  labels:
                    severity: critical
                  annotations:
                    summary: "Prometheus cannot see the k3s cluster"
                    description: "No k3s API server has been scraped successfully for 10 minutes: the servers are down, or the token in kv/default/monitoring/k3s no longer works, or discovery is broken. Every other k3s alert is blind until this clears."

                # --- etcd (embedded, one member per server) ---
                - alert: K3sEtcdNoLeader
                  expr: etcd_server_has_leader == 0
                  for: 1m
                  labels:
                    severity: critical
                  annotations:
                    summary: "k3s etcd member on {{ $labels.node }} has no leader"
                    description: "This etcd member has seen no leader for a minute. With a quorum lost the API is read-only or down."

                - alert: K3sEtcdLeaderFlapping
                  # Same reasoning as ConsulLeaderFlapping: a planned rolling
                  # restart of the three servers is a handful of handoffs.
                  expr: max(increase(etcd_server_leader_changes_seen_total[1h])) > 3
                  labels:
                    severity: warning
                  annotations:
                    summary: "k3s etcd leadership is flapping"
                    description: "etcd has changed leader more than 3 times in the last hour."

                - alert: K3sEtcdSlowDiskSync
                  # etcd's own guidance: p99 WAL fsync above 500ms for 10m
                  # means the disk cannot keep up, and elections follow.
                  expr: histogram_quantile(0.99, sum by (le, node) (rate(etcd_disk_wal_fsync_duration_seconds_bucket[5m]))) > 0.5
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "k3s etcd disk sync is slow on {{ $labels.node }}: p99 {{ $value | humanizeDuration }}"
                    description: "The 99th percentile of etcd's WAL fsync has been over 500ms for 10 minutes. etcd shares its disk with the root filesystem and Nomad's data here."

                - alert: K3sEtcdDatabaseNearQuota
                  expr: (etcd_mvcc_db_total_size_in_bytes / etcd_server_quota_backend_bytes) > 0.8
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "k3s etcd database on {{ $labels.node }} is {{ $value | humanizePercentage }} of its quota"
                    description: "At the quota etcd goes read-only (a NOSPACE alarm). Compact and defragment before then."

                # --- nodes ---
                - alert: K3sNodeNotReady
                  expr: kube_node_status_condition{condition="Ready", status="true"} == 0
                  for: 5m
                  labels:
                    severity: critical
                  annotations:
                    summary: "k3s node {{ $labels.node }} is not Ready"
                    description: "The kubelet on this node has not reported Ready for 5 minutes; its pods will be rescheduled."

                - alert: K3sNodePressure
                  expr: max by (node, condition) (kube_node_status_condition{condition=~"MemoryPressure|DiskPressure|PIDPressure", status="true"}) == 1
                  for: 5m
                  labels:
                    severity: warning
                  annotations:
                    summary: "k3s node {{ $labels.node }} reports {{ $labels.condition }}"
                    description: "The kubelet has reported this pressure condition for 5 minutes, and starts evicting pods under it."

                # --- workloads ---
                - alert: K3sPodRestartingFrequently
                  # Mirrors NomadAllocationsRestartingFrequently, but per
                  # container here, since Kubernetes does label it.
                  expr: increase(kube_pod_container_status_restarts_total[15m]) > 3
                  labels:
                    severity: warning
                  annotations:
                    summary: "{{ $labels.namespace }}/{{ $labels.pod }} ({{ $labels.container }}) is restarting frequently"
                    description: "This container has restarted more than 3 times in 15 minutes."

                - alert: K3sDeploymentUnavailable
                  expr: kube_deployment_status_replicas_unavailable > 0
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "Deployment {{ $labels.namespace }}/{{ $labels.deployment }} has unavailable replicas"
                    description: "A replica has been unavailable for 10 minutes. The equivalent of a Nomad job allocation failing."

                - alert: K3sDaemonSetUnavailable
                  expr: kube_daemonset_status_number_unavailable > 0
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "DaemonSet {{ $labels.namespace }}/{{ $labels.daemonset }} is unavailable on a node"
                    description: "A pod of this DaemonSet has been unavailable for 10 minutes."

                - alert: K3sPodNotRunning
                  expr: kube_pod_status_phase{phase=~"Pending|Failed|Unknown"} == 1
                  for: 15m
                  labels:
                    severity: warning
                  annotations:
                    summary: "Pod {{ $labels.namespace }}/{{ $labels.pod }} has been {{ $labels.phase }} for 15 minutes"
                    description: "It never reached, or left, the Running state."

                # --- networking ---
                - alert: K3sCiliumControllersFailing
                  expr: max by (node) (cilium_controllers_failing) > 0
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "Cilium has failing controllers on {{ $labels.node }}"
                    description: "One or more of the agent's background controllers has been failing for 10 minutes."

                # --- backups ---
                - alert: K3sVaultSnapshotStale
                  # The nightly Vault raft snapshot (k8s/platform/vault-snapshot/vault-snapshot.yaml, 03:12).
                  # Fires when the last SUCCESSFUL run is over 26h old, which covers
                  # a failing job, a job that never ran and a CronJob someone
                  # suspended, none of which would otherwise page. `absent` covers
                  # the CronJob being deleted (or never created).
                  expr: |
                    (time() - max(kube_cronjob_status_last_successful_time{namespace="vault-snapshot", cronjob="vault-snapshot"}) > 26 * 3600)
                    or
                    absent(kube_cronjob_status_last_successful_time{namespace="vault-snapshot", cronjob="vault-snapshot"})
                  for: 15m
                  labels:
                    severity: critical
                  annotations:
                    summary: "The nightly Vault raft snapshot has not succeeded in over 26 hours"
                    description: "The vault-snapshot CronJob on k3s has no successful run in the last 26 hours (or does not exist). Vault is the one backup that cannot be reconstructed from manifests. Check `kubectl -n vault-snapshot get jobs` and the logs of the latest one; snapshots land in /clusterdata/vault-snapshots."

                - alert: K3sConsulSnapshotStale
                  # The nightly Consul snapshot (k8s/platform/consul-snapshot/consul-snapshot.yaml,
                  # 03:27), same shape as the Vault one above: no successful run in 26h, or
                  # the CronJob missing. Consul holds the service catalog, the ACLs and the
                  # mesh intentions, and snapshots are the only copy.
                  expr: |
                    (time() - max(kube_cronjob_status_last_successful_time{namespace="consul-snapshot", cronjob="consul-snapshot"}) > 26 * 3600)
                    or
                    absent(kube_cronjob_status_last_successful_time{namespace="consul-snapshot", cronjob="consul-snapshot"})
                  for: 15m
                  labels:
                    severity: critical
                  annotations:
                    summary: "The nightly Consul snapshot has not succeeded in over 26 hours"
                    description: "The consul-snapshot CronJob on k3s has no successful run in the last 26 hours (or does not exist). Check `kubectl -n consul-snapshot get cronjob,jobs` and the log of the latest job."

                - alert: K3sEtcdSnapshotCopyStale
                  # k3s snapshots etcd at 00:00 and 12:00 and k3s-snapshot-copy puts each
                  # on the share at :15 (os/usr/local/bin/k3s-snapshot-copy), publishing the
                  # newest copy's time through node-exporter's textfile collector. Over 27h
                  # old means a whole cycle was missed: the timer stopped, the copy fails
                  # (the share is not mounted), or k3s stopped snapshotting. The value is an
                  # absolute timestamp, so a dead timer ages into this alert by itself.
                  # The second half covers the metric being absent or a server missing from
                  # it (node-exporter not reading the directory, the file never written);
                  # three is the number of k3s servers.
                  expr: |
                    (time() - k3s_etcd_snapshot_copy_newest_timestamp_seconds > 27 * 3600)
                    or on() ((count(k3s_etcd_snapshot_copy_newest_timestamp_seconds) or vector(0)) < 3)
                  for: 15m
                  labels:
                    severity: critical
                  annotations:
                    summary: "k3s etcd snapshot copies to the share are stale or missing"
                    description: "A k3s server's newest etcd snapshot copy on the share is over 27 hours old, or fewer than three servers report one. Without the copies, losing a node also loses its restore points. Check `systemctl status k3s-snapshot-copy.timer` and `journalctl -u k3s-snapshot-copy` on the server, and that /clusterdata is mounted."

                # --- certificates ---
                - alert: K3sClientCertExpiringSoon
                  # apiserver_client_certificate_expiration_seconds observes the
                  # remaining lifetime of every client certificate used against
                  # the API (the kubelets', the admin kubeconfig's); a request
                  # landing in the 30-day bucket means one is about to lapse.
                  # k3s re-issues certificates inside 90 days of expiry when it
                  # restarts, so a restart is the usual fix. The 30-day bucket's
                  # le label is rendered "2.592e+06", not "2592000": a selector
                  # on the integer silently matches nothing.
                  expr: sum by (node) (increase(apiserver_client_certificate_expiration_seconds_bucket{job="k3s-apiserver", le="2.592e+06"}[5m])) > 0
                  labels:
                    severity: warning
                  annotations:
                    summary: "A client certificate used against the k3s API on {{ $labels.node }} expires within 30 days"
                    description: "k3s certificates last a year and are re-issued on a restart within 90 days of expiry. Restart the servers (one at a time) to renew them."

                # The k3s Traefik's wildcard is issued by the Vault Secrets
                # Operator, which renews at 10d left (expiryOffset in
                # k8s/platform/traefik-internal/certificate.yaml), like Nomad's pkiCert.
                # Same threshold and same "take the newest serial" reasoning as
                # InternalWildcardCertExpiringSoon.
                - alert: K3sInternalWildcardCertExpiringSoon
                  expr: (max by (instance, node) (traefik_tls_certs_not_after{job="k3s-traefik", cn="*.service.home"}) - time()) < 9 * 86400
                  labels:
                    severity: warning
                  annotations:
                    summary: "k3s Traefik's *.service.home wildcard is expiring soon on {{ $labels.node }}"
                    description: "The wildcard (VaultPKISecret from pki_int) expires in under 9 days, i.e. the Vault Secrets Operator should already have re-issued it and hasn't."

                # Flux (k8s/platform/observability/flux-state-metrics.yaml exports one
                # gotk_resource_info series per Flux object). Every push makes the units that
                # depend on a changed one show "not Ready" for a minute or two while Flux walks
                # the dependency chain (measured 2026-12-11), so the wait is long.
                - alert: K3sFluxNotReady
                  expr: gotk_resource_info{customresource_kind=~"Kustomization|GitRepository", ready!="True", suspended!="true"}
                  for: 15m
                  labels:
                    severity: warning
                  annotations:
                    summary: "Flux {{ $labels.customresource_kind }} {{ $labels.name }} has not been Ready for 15 minutes"
                    description: "A push is not being applied, or the source cannot be fetched from GitHub. `flux get kustomizations` names the one that is stuck and why; `flux logs` has the detail. A bad push leaves the cluster on the last good revision."

                # bin/k8s-handoff suspends the unit that owns a Deployment and `resume` gives it
                # back once the commit is on origin/main. A unit left suspended is not being
                # enforced, and the next person to push to it will wonder why nothing happened.
                - alert: K3sFluxSuspended
                  expr: gotk_resource_info{customresource_kind="Kustomization", suspended="true"}
                  for: 2h
                  labels:
                    severity: warning
                  annotations:
                    summary: "Flux unit {{ $labels.name }} has been suspended for 2 hours"
                    description: "Flux is not reconciling this unit. If a handoff left it so, push the commit and run `bin/k8s-handoff resume <namespace>/<deployment>`; otherwise `flux resume kustomization {{ $labels.name }}`."

                # The metrics themselves: with no gotk_resource_info the two alerts above are blind.
                - alert: K3sFluxMetricsAbsent
                  expr: absent(gotk_resource_info{customresource_kind="Kustomization"})
                  for: 10m
                  labels:
                    severity: warning
                  annotations:
                    summary: "No Flux metrics for 10 minutes"
                    description: "The flux-state-metrics pod in observability is down or not being scraped, so a Flux unit that stops being Ready would go unnoticed."
        EOF

        destination   = "local/alerts.yml"
        change_mode   = "signal"
        change_signal = "SIGHUP"
        env           = false
      }

      config {
        image = "prom/prometheus:v3.16.0"

        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        args = [
          "--storage.tsdb.path", "/opt/prometheus",
          "--storage.tsdb.retention.time", "365d",
          "--enable-feature", join(",", [
            "promql-experimental-functions",
            "use-uncached-io",
          ]),
        ]
        volumes = [
          "local/prometheus.yml:/prometheus/prometheus.yml",
          "local/alerts.yml:/prometheus/alerts.yml",
          "/etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro",
          "/clusterdata/prometheus:/opt/prometheus:rw",
        ]
      }

      resources {
        cpu        = 100
        memory     = 1024
        memory_max = 2048
      }
    }

    service {
      name = "prometheus"
      port = 9090

      tags = [
        "traefik.enable=true",
        # Lets the browser (homelabdash) fetch /api/v1/alerts cross-origin
        # from d.service.home. Internal Traefik only, so this doesn't widen
        # public exposure.
        "traefik.http.routers.prometheus.middlewares=cors-allow-all@file",
      ]

      connect {
        sidecar_service {}

        sidecar_task {
          resources {
            cpu    = 50
            memory = 48
          }
        }
      }

      check {
        type     = "http"
        path     = "/-/healthy"
        name     = "http"
        interval = "5s"
        timeout  = "2s"
        expose   = true
      }
    }
  }
}
