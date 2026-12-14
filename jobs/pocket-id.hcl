job "pocket-id" {
  datacenters = ["dc1"]
  type        = "service"

  ui {
    description = "A simple and easy-to-use OIDC provider that allows users to authenticate with passkeys"
    link {
      label = "Upstream"
      url   = "https://pocket-id.org"
    }
    link {
      label = "GitHub"
      url   = "https://github.com/pocket-id/pocket-id"
    }
    link {
      label = "Container Image"
      url   = "https://github.com/pocket-id/pocket-id/pkgs/container/pocket-id"
    }
  }

  group "pocket-id" {
    network {
      mode = "bridge"

      dns {
        servers = ["172.17.0.1"]
      }

      port "envoy_metrics" { to = 9102 }
    }

    ephemeral_disk {
      # Pocket ID's cache (CACHE_PATH below): GeoLite2-City.mmdb, default profile pictures and, on
      # the first start of a major version, the upgrade tool it downloads and runs from here. Nothing
      # in it needs to persist, but migrate keeps the GeoLite download across a reschedule.
      size    = 300 # MB
      migrate = true
    }

    task "server" {
      driver = "docker"

      # v3's image is distroless and runs as 65532, and no longer chowns what is mounted. The data
      # directory on the share belongs to 1000:1000 (its `keys` directory is mode 700), so keep
      # running as that user rather than changing ownership: it is what the upgrade guide's
      # `user:` option is for, and restoring a backup into v2 then needs no chown either.
      user = "1000:1000"

      config {
        image = "ghcr.io/pocket-id/pocket-id:v3.1.0"

        volumes = [
          "/clusterdata/pocket-id:/app/data:rw",
        ]
      }

      env {
        TZ = "America/New_York"

        HOST        = "127.0.0.1"
        PORT        = "1411"
        APP_URL     = "https://id.falconindy.com"
        TRUST_PROXY = "true"
        # v3 keeps downloadable files in a cache folder (the GeoLite database follows it). The
        # allocation's data directory is world-writable, on a filesystem that allows running
        # programs, which the first-start upgrade tool needs.
        CACHE_PATH = "/alloc/data/cache"
      }

      vault {}

      template {
        data        = <<-EOF
          {{ with (secret "kv/data/default/pocket-id").Data.data }}
            ENCRYPTION_KEY="{{ .encryption_key }}"
            DB_CONNECTION_STRING="postgres://pocketid:{{ .postgres_password }}@postgres.virtual.home:80/pocketid?sslmode=disable"
            MAXMIND_LICENSE_KEY="{{ .maxmind_license_key }}"
          {{ end }}
        EOF
        destination = "secrets/env"
        env         = true
      }

      resources {
        cpu    = 100
        memory = 256
      }
    }

    service {
      name = "pocket-id"
      port = 1411

      meta {
        envoy_metrics_port = "${NOMAD_HOST_PORT_envoy_metrics}"
      }

      tags = [
        # The public edge on k3s (k8s/platform/ingress-public) reaches pocket-id through this
        # Traefik, with the public Host kept, so the internal instance needs a router for it.
        # Only the public name, not the default `<name>.service.home`: nothing uses the old one
        # and this adds no new internal name. Remove with the Nomad edge's tags below when
        # pocket-id moves to k3s (the edge then points straight at the pod).
        "traefik.enable=true",
        "traefik.http.routers.${NOMAD_JOB_NAME}.rule=Host(`id.falconindy.com`)",
        "traefik-ingress.enable=true",
        "traefik-ingress.http.routers.${NOMAD_JOB_NAME}.rule=Host(`id.falconindy.com`)",
      ]

      connect {
        sidecar_service {
          proxy {
            transparent_proxy {
              no_dns = true
            }

            expose {
              path {
                path            = "/metrics"
                protocol        = "http"
                local_path_port = 9102
                listener_port   = "envoy_metrics"
              }
            }
          }
        }

        sidecar_task {
          resources {
            cpu    = 50
            memory = 48
          }
        }
      }

      check {
        type     = "http"
        path     = "/healthz"
        interval = "10s"
        timeout  = "2s"
        expose   = true
      }
    }
  }
}
