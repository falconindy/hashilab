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
      # Storage for GeoLite2-City.mmdb.
      size    = 300 # MB
      migrate = true
    }

    task "server" {
      driver = "docker"

      config {
        image = "ghcr.io/pocket-id/pocket-id:v2.19.3"

        volumes = [
          "/clusterdata/pocket-id:/app/data:rw",
        ]
      }

      env {
        TZ = "America/New_York"

        HOST            = "127.0.0.1"
        PORT            = "1411"
        APP_URL         = "https://id.falconindy.com"
        TRUST_PROXY     = "true"
        GEOLITE_DB_PATH = "/alloc/data/GeoLite2-City.mmdb"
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
