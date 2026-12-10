job "coredns" {
  datacenters = ["dc1"]
  type        = "system"

  update {
    max_parallel     = 1
    min_healthy_time = "10s"
    auto_revert      = true
  }

  ui {
    description = "A plugin-driven DNS server/forwarder"
    link {
      label = "Upstream"
      url   = "https://coredns.io"
    }
    link {
      label = "GitHub"
      url   = "https://github.com/coredns/coredns"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/r/coredns/coredns"
    }
  }

  group "coredns" {
    network {
      mode = "bridge"

      dns {
        servers = ["172.17.0.1"]
      }

      port "dns" {
        static = 53
      }

      port "metrics" {}
      port "health" {}
    }

    task "server" {
      driver = "docker"

      config {
        image = "coredns/coredns:1.15.0"
        ports = ["dns", "metrics", "health"]

        cap_add      = ["NET_BIND_SERVICE"]
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        args = ["-conf", "/local/corefile"]
      }

      # An explicit consul identity is needed to render the config.
      consul {}

      template {
        # render with: consul-template -once -dry -template jobs/coredns.hcl
        data          = <<-EOF
          (default) {
            errors
            prometheus :{$NOMAD_PORT_metrics}
          }

          . {
            {{- with service "adguard-dns" }}
            forward . {{ range . }}{{ .Address }}:{{ .Port }} {{ end }}{
              policy round_robin
              health_check 5s
            }
            {{- else }}
            # Only used while no adguard-dns instance is registered (e.g. an
            # AdGuard restart). DoT so the fallback isn't plaintext either;
            # tls_servername covers the whole block, hence Google-only.
            forward . tls://8.8.8.8 tls://8.8.4.4 {
              tls_servername dns.google
              health_check 5s
            }
            {{- end }}

            cache {
              success 1000
              prefetch 5 10m
              serve_stale 1h immediate
            }

            health :{$NOMAD_PORT_health}

            import default
          }

          home.:53 consul.:53 {
            {{- /*
              Per-name DNS flip (K3S_MIGRATION.md, 3.1). Each key under dns/flip/ in
              Consul KV names a hostname (dns/flip/d for d.service.home) that is
              answered with the k3s ingress address instead of Nomad's Traefik.
              Flip:  consul kv put dns/flip/<name> "<why, when>"
              Undo:  consul kv delete dns/flip/<name>
              These rules come BEFORE the Traefik rewrites below because the first
              matching rewrite wins, so a flipped name never reaches them. Only a
              valid hostname label becomes a rule: key names are written into this
              config, and a malformed one must not be able to add directives.
            */}}
            {{- range ls "dns/flip" }}
              {{- if .Key | sprig_regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" }}
            rewrite name exact {{ .Key }}.service.home k3s-ingress.service.home
              {{- end }}
            {{- end }}
            {{- /* load balance requests to traefik instances if possible */}}
            {{- range $tag, $services := services | byTag -}}
              {{- if eq $tag "traefik.enable=true" }}{{- range $services }}
                {{- if not (.Name | sprig_hasSuffix "-sidecar-proxy") }}
            rewrite name exact {{ .Name }}.service.home traefik.service.home
                {{- end }}
              {{- end }}{{ end }}
            {{- end }}

            # What a flipped name is rewritten to (above) is answered here, with the
            # k3s ingress's MetalLB address (k8s/platform/metallb/pool.yaml). A short TTL so
            # an undo takes effect in seconds. The second block gives every other
            # query type (AAAA, HTTPS, ...) an empty "no data" answer rather than
            # letting it fall through to Consul, which would say NXDOMAIN for this
            # made-up name, and some resolvers then discard the A answer too.
            # The rewrite plugin restores the original name in the answer.
            # `fallthrough` is REQUIRED on both: without it a query whose name does
            # not match (every ordinary *.service.home lookup) is answered SERVFAIL
            # here instead of being passed on to Consul.
            template IN A service.home {
              match "^k3s-ingress\.service\.home\.$"
              answer "k3s-ingress.service.home. 10 IN A 10.0.100.200"
              fallthrough
            }
            template IN ANY service.home {
              match "^k3s-ingress\.service\.home\.$"
              rcode NOERROR
              fallthrough
            }

            forward . {$NOMAD_HOST_IP_dns}:8600

            header {
              response set ra # set RecursionAvailable flag
            }

            import default
          }

          i.falconindy.com.:53 {
            {{- /*
              The new app names (K3S_MIGRATION.md, section 11.3): every one-label name
              under i.falconindy.com, and the apex i.falconindy.com itself (the homelab
              dashboard), is answered with the k3s ingress address, statically.
              No flip, no Consul: the k3s Traefik is the front door for all of them
              (k8s/platform/front-door passes through the services still on Nomad).
              A longer match than `.` above, so it wins for this zone only.

              CoreDNS's own template syntax for the name is written as a quoted string
              inside this file's template action in the answer below, because this
              file's template engine would otherwise try to evaluate it.

              Every template needs `fallthrough` except the last: a template whose
              pattern does not match the name ends the query with SERVFAIL, instead of
              trying the next one (tested). In order: the one-label name gets its A
              record; every other record type for it gets an empty NOERROR answer, so a
              resolver does not take a missing AAAA/HTTPS as a reason to discard the A;
              anything else (a.b.i.falconindy.com) is NXDOMAIN.
            */}}
            template IN A i.falconindy.com {
              match "^([^.]+\.)?i\.falconindy\.com\.$"
              answer "{{ "{{ .Name }}" }} 60 IN A 10.0.100.200"
              fallthrough
            }
            template IN ANY i.falconindy.com {
              match "^([^.]+\.)?i\.falconindy\.com\.$"
              rcode NOERROR
              fallthrough
            }
            template IN ANY i.falconindy.com {
              rcode NXDOMAIN
            }

            header {
              response set ra # set RecursionAvailable flag
            }

            import default
          }
        EOF
        destination   = "local/corefile"
        change_mode   = "signal"
        change_signal = "SIGUSR1"
      }

      resources {
        cpu    = 100
        memory = 64
      }
    }

    service {
      name = "coredns"
      port = "health"

      meta {
        coredns_metrics_port = "${NOMAD_HOST_PORT_metrics}"
      }

      check {
        type     = "http"
        path     = "/health"
        interval = "10s"
        timeout  = "2s"
      }
    }
  }
}
