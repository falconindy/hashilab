job "tailscale" {
  datacenters = ["dc1"]
  type        = "service"

  ui {
    description = "A zero-config VPN built on WireGuard"
    link {
      label = "Upstream"
      url   = "https://tailscale.com"
    }
    link {
      label = "GitHub"
      url   = "https://github.com/tailscale/tailscale"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/r/tailscale/tailscale"
    }
  }

  group "tailscale" {
    network {
      dns {
        servers = ["172.17.0.1"]
      }

      port "http" {}
    }

    task "server" {
      driver = "docker"

      config {
        image        = "tailscale/tailscale:v1.106.3"
        network_mode = "host"

        cap_add      = ["NET_ADMIN", "NET_RAW"]
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        volumes = [
          "/clusterdata/tailscale:/var/lib/tailscale:rw"
        ]

        devices = [
          {
            host_path      = "/dev/net/tun",
            container_path = "/dev/net/tun",
          },
        ]
      }

      vault {}

      env {
        TS_USERSPACE  = "true"
        TS_STATE_DIR  = "/var/lib/tailscale/tailscaled.state"
        TS_EXTRA_ARGS = "--advertise-exit-node  --advertise-tags=tag:homelab"

        TS_HOSTNAME = "homelab"
        TS_ROUTES   = "10.0.1.0/24,10.0.20.0/24,10.0.100.0/24"

        TS_LOCAL_ADDR_PORT     = "${NOMAD_ADDR_http}"
        TS_ENABLE_HEALTH_CHECK = "true"
        TS_ENABLE_METRICS      = "true"

        # No UPnP/NAT-PMP/PCP: the router offers none, and the router already
        # keeps the outbound port stable for direct connections. This otherwise
        # just generates noise in the host firewall logs.
        TS_DISABLE_PORTMAPPER = "true"
      }

      template {
        data        = <<-EOF
          {{ with (secret "kv/data/default/tailscale").Data.data }}
            TS_AUTHKEY="{{ .auth_key }}"
          {{ end }}
        EOF
        destination = "secrets/env"
        env         = true
      }

      service {
        name = "tailscale"
        port = "http"

        check {
          type     = "http"
          path     = "/healthz"
          interval = "10s"
          timeout  = "2s"
        }
      }

      resources {
        cpu    = 100
        memory = 128
      }
    }
  }
}
