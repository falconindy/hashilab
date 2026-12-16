job "traefik" {
  datacenters = ["dc1"]
  type        = "service"

  ui {
    description = "A modern HTTP reverse proxy and load balancer"
    link {
      label = "Upstream"
      url   = "https://traefik.io"
    }
    link {
      label = "GitHub"
      url   = "https://github.com/traefik/traefik"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/_/traefik"
    }
  }

  update {
    max_parallel     = 1
    min_healthy_time = "10s"
    auto_revert      = true
  }

  group "traefik" {
    count = 2

    network {
      mode = "bridge"

      dns {
        servers = ["172.17.0.1"]
      }

      port "http" { static = 80 }
      port "https" { static = 443 }

      port "envoy_metrics" { to = 9102 }
    }

    service {
      name = "traefik"
      port = "https"

      tags = [
        "traefik.enable=true",
        "homelabdash.uri=/dashboard/",
      ]

      meta {
        envoy_metrics_port = "${NOMAD_HOST_PORT_envoy_metrics}"
      }

      connect {
        sidecar_service {}

        sidecar_task {
          resources {
            cpu    = 50
            memory = 48
          }
        }
      }
    }

    task "server" {
      driver = "docker"

      config {
        image = "traefik:v3.8.2"

        cap_add      = ["NET_BIND_SERVICE"]
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        volumes = [
          "local/traefik.yml:/etc/traefik/traefik.yml:ro",
        ]
      }

      # The traefik JWT role (tofu module.vault_nomad_wi) is pinned to this job
      # and may issue from pki_int/issue/traefik, which signs only *.service.home.
      vault {
        role = "traefik"
      }

      # Provisions a Consul token from this task's workload identity (injected as
      # CONSUL_TOKEN, used for the endpoint.token below). Under default_policy =
      # "deny" the connectaware provider can't ride the read-only anonymous token
      # to fetch its /v1/agent/connect/ca/leaf/traefik cert; this token carries
      # service:write "traefik" via the `traefik` role (tofu module.consul_nomad_wi).
      consul {}

      template {
        data        = <<-EOF
          {{- with secret "pki_int/cert/ca_chain" }}
            {{- .Data.ca_chain }}
          {{ end }}
        EOF
        destination = "local/home.pem"
      }

      # One wildcard cert per alloc, issued straight from pki_int. Each instance
      # mints its own, so nothing has to be shared between them and there's no
      # ACME challenge to route to the right instance. Leaf + issuing CA are
      # inlined into a file-provider config; Traefik hot-reloads it when
      # pkiCert re-renders it ahead of expiry. pkiCert re-issues at a fixed
      # 90% of the cert's lifetime (consul-template's default, which Nomad
      # doesn't expose), so the 100d ttl is what buys a ~10d renewal margin.
      template {
        data                 = <<-EOF
          {{- with pkiCert "pki_int/issue/traefik" "common_name=*.service.home" "ttl=2400h" }}
          tls:
            certificates:
              - certFile: |
          {{ indent 8 .Cert }}
          {{ indent 8 .CA }}
                keyFile: |
          {{ indent 8 .Key }}
          {{- end }}
        EOF
        destination          = "secrets/dynamic/tls.yml"
        change_mode          = "noop"
        error_on_missing_key = true
      }

      template {
        left_delimiter  = "[["
        right_delimiter = "]]"
        data            = <<-EOF
          entryPoints:
            http:
              address: :80
              asDefault: false
              forwardedHeaders:
                insecure: false
                # The k3s Traefik, the front door for *.i.falconindy.com, passes requests on
                # to this one and sets X-Forwarded-For to the real client. Trust it, so the
                # backends see that client instead of the k3s node (Home Assistant's trusted
                # networks and ip_ban depend on it). The nodes, for a hop from another node
                # (masqueraded to its address), and the pod CIDR, for a hop from a pod on
                # the same node (which keeps its own address). Nothing else is trusted.
                trustedIPs: &forwardedTrustedIPs
                  - 10.0.100.100/32
                  - 10.0.100.101/32
                  - 10.0.100.102/32
                  - 10.42.0.0/16
              proxyProtocol:
                insecure: false
                trustedIPs: &trustedIPs
                  - 172.16.0.0/12
                  - 172.26.64.0/20
                  - 127.0.0.1/32
                  - 10.0.1.0/24
                  - 10.0.100.0/24
              http:
                middlewares:
                  - internal-only@file
                  - customheaders@file

            https:
              address: :443
              asDefault: true
              forwardedHeaders:
                insecure: false
                trustedIPs: *forwardedTrustedIPs
              proxyProtocol:
                insecure: false
                trustedIPs: *trustedIPs
              http:
                aliasHeadersStrategy: reject
                middlewares:
                  - internal-only@file
                  - securedheaders@file
                  - customheaders@file
                tls: {}

          api:
            dashboard: true
            insecure: false

          ping:
            entrypoint: http

          log:
            level: INFO

          accessLog:
            format: json
            fields:
              names:
                StartUTC: drop

          providers:
            consulCatalog:
              prefix: traefik
              connectaware: true
              connectByDefault: true
              watch: true
              exposedByDefault: false
              servicename: traefik
              # Three names, so a service answers to its old name directly, to its new one
              # through the k3s Traefik's pass-through (k8s/platform/front-door), and to its
              # public one through the public edge on k3s (k8s/platform/ingress-public), which
              # sends the request here with the public Host kept (K3S_MIGRATION.md, E7). The
              # public name only matters for a service that is public under its own name
              # (homeassistant, immich); pocket-id is public as id.falconindy.com and says so in
              # its own tags. Nothing resolves these names to this Traefik from outside: the
              # public DNS names point at the router, and internal-only still applies.
              defaultRule: Host(`{{ .Name }}.service.home`) || Host(`{{ .Name }}.i.falconindy.com`) || Host(`{{ .Name }}.falconindy.com`)

              endpoint:
                address: consul.service.home:8501
                scheme: https
                token: [[ env "CONSUL_TOKEN" ]]
                tls:
                  ca: [[ env "NOMAD_TASK_DIR" ]]/home.pem

            file:
              directory: [[ env "NOMAD_SECRETS_DIR" ]]/dynamic
              watch: true

          metrics:
            prometheus:
              addEntryPointsLabels: true
              addRoutersLabels: true
              entryPoint: https
        EOF
        destination     = "local/traefik.yml"
      }

      template {
        left_delimiter  = "[["
        right_delimiter = "]]"
        data            = <<-EOF
          http:
            routers:
              api-dashboard:
                rule: Host(`traefik.service.home`) && (PathPrefix(`/api`) || PathPrefix(`/dashboard`))
                entrypoints: https
                service: api@internal
                middlewares:
                  - cors-allow-all

            middlewares:
              securedheaders:
                headers:
                  forcestsheader: true
                  sslRedirect: true
                  STSPreload: true
                  ContentTypeNosniff: true
                  BrowserXssFilter: true
                  STSIncludeSubdomains: true
                  STSSeconds: 315360000

              customheaders:
                headers:
                  customResponseHeaders:
                    X-Backend-Name: [[ env "attr.unique.hostname" ]]

              cors-allow-all:
                headers:
                  accessControlAllowOriginList: ["*"]
                  accessControlAllowMethods:
                    - GET
                  accessControlAllowHeaders:
                    - Content-Type
                    - Authorization
                  accessControlAllowCredentials: true
                  accessControlMaxAge: 100
                  addVaryHeader: true

              internal-only:
                ipAllowList:
                  sourceRange:
                    - 127.0.0.1/32
                    - 172.26.64.0/20
                    - 10.0.1.0/24
                    # 10.0.20.0/24 (local-only device VLAN) deliberately
                    # excluded: those devices never need the web UIs.
                    - 10.0.100.0/24
                    # k3s pod CIDR. A pod calling a Nomad service through this
                    # proxy arrives with its own pod address when it runs on the
                    # SAME node as this instance, and masqueraded to its own node's
                    # address (10.0.100.0/24, admitted above) when it runs on
                    # another. This entry is what covers the same-node case. Same
                    # trust as the Nomad bridge range above: workloads in the
                    # homelab, not the LAN.
                    - 10.42.0.0/16

          tls:
            options:
              default:
                sniStrict: true
                minVersion: VersionTLS12
                curvePreferences:
                  - CurveP521
                  - CurveP384
                cipherSuites:
                  - TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
                  - TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
                  - TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
                  - TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305
                  - TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305
              mintls13:
                minVersion: VersionTLS13
        EOF
        destination     = "secrets/dynamic/static_providers.yml"
      }

      env {
        TZ = "America/New_York"
      }

      resources {
        cpu    = 500
        memory = 128
      }
    }
  }
}
