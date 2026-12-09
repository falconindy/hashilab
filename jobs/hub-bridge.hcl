job "hub-bridge" {
  datacenters = ["dc1"]
  type        = "service"

  update {
    max_parallel     = 1
    min_healthy_time = "10s"
    auto_revert      = true
  }

  ui {
    description = "Transitional TLS front door that lets k3s pods reach the mosquitto, postgres and go2rtc hubs without joining the Consul mesh"
    link {
      label = "Upstream"
      url   = "https://www.haproxy.org"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/_/haproxy"
    }
  }

  # TRANSITIONAL (K3S_MIGRATION.md, section 3.2 and item 0.5): exists only while
  # consumers of the three hubs are on k3s but the hubs are still on Nomad
  # (phases 6 to 7), and is retired with them. Retire it by stopping the job and
  # removing its intentions and Vault/Nomad roles (tofu).
  #
  # A pod on k3s cannot use the Consul mesh, so it cannot reach a hub directly.
  # This job is an ordinary mesh CONSUMER of mosquitto, postgres and go2rtc (the
  # intentions are in tofu), so nothing about the hubs or their existing consumers
  # changes, and the Home Assistant and maramon jobs are not touched. It re-exposes
  # each hub as a TLS listener on a static host port; a small forwarder next to the
  # pod (k8s/platform/hub-bridge) listens on the loopback port the app already uses and
  # speaks TLS to these ports, so apps keep their config unchanged.
  #
  #   hub-bridge.service.home:18883  ->  mosquitto  (MQTT)
  #   hub-bridge.service.home:15432  ->  postgres   (PostgreSQL)
  #   hub-bridge.service.home:11984  ->  go2rtc     (HTTP API)
  #
  # The hubs authenticate for themselves (mosquitto: password file and ACLs,
  # postgres: passwords), so this layer is transport security plus an allow-list.
  #
  # WHY THE ALLOW-LIST IS HERE and not in the host firewall: a bridge-mode job's
  # published ports are DNAT'd into the container and go through the forward hook,
  # which the nftables role deliberately does not filter. So HAProxy admits only
  # k3s sources, and which address a pod shows depends on where it runs: a pod on
  # the SAME node as the instance arrives with its own pod address (10.42.0.0/16);
  # a pod on ANOTHER node is masqueraded to that node's address as it leaves it
  # (observed: 10.0.100.102 for a pod on nomad2). So both the pod CIDR and the three
  # k3s node addresses are admitted. Node addresses also cover host processes and
  # Nomad containers on those nodes (they masquerade to the node address too); that
  # is accepted, since the hubs authenticate for themselves and Nomad consumers have
  # the mesh. Nomad's own bridge (172.26.64.0/20) and the rest of the LAN are not
  # admitted.
  #
  # Like the registry it is NOT behind Traefik: no traefik.enable tag, so
  # `hub-bridge.service.home` is the Consul answer, i.e. the two nodes running an
  # instance, the same on cluster nodes and for pods (the k3s CoreDNS forwards
  # `home` to the Nomad CoreDNS).
  group "bridge" {
    # Two instances, as the plan requires: after Home Assistant and maramon move
    # they depend on this until the hubs follow. The static ports already force
    # one per node.
    count = 2

    constraint {
      operator = "distinct_hosts"
      value    = "true"
    }

    network {
      mode = "bridge"

      dns {
        servers = ["172.17.0.1"]
      }

      port "mqtt" { static = 18883 }
      port "postgres" { static = 15432 }
      port "go2rtc" { static = 11984 }

      port "envoy_metrics" { to = 9102 }
    }

    task "haproxy" {
      driver = "docker"

      config {
        image = "haproxy:3.5.0-alpine"

        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        volumes = [
          "local/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro",
        ]
      }

      # pki_int/issue/hub-bridge signs only hub-bridge.service.home.
      vault {
        role = "hub-bridge"
      }

      # Leaf, issuing CA and key in one PEM, which is what HAProxy's `crt` takes
      # (pkiCert issues once per template, so one file keeps cert and key paired).
      # It re-issues at 90% of the 100d ttl, and a renewal restarts the task; the
      # other instance carries the load meanwhile (they renew independently).
      template {
        data                 = <<-EOF
          {{- with pkiCert "pki_int/issue/hub-bridge" "common_name=hub-bridge.service.home" "ttl=2400h" }}
          {{ .Cert }}
          {{ .CA }}
          {{ .Key }}
          {{- end }}
        EOF
        destination          = "secrets/tls.pem"
        change_mode          = "restart"
        error_on_missing_key = true
      }

      template {
        data        = <<-EOF
          global
            log stdout format raw local0 info
            maxconn 512
            ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets
            ssl-default-bind-ciphersuites TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256
            ssl-default-bind-ciphers ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256

          defaults
            mode tcp
            log global
            option tcplog
            option clitcpka
            option srvtcpka
            timeout connect 5s
            # MQTT and database connections are long-lived; clients keep them alive.
            timeout client  24h
            timeout server  24h

          # Only k3s sources may use the bridge: the pod CIDR and the k3s nodes'
          # own addresses (see the comment at the top of the job for why). The
          # condition is inline in each frontend: HAProxy does not allow an `acl`
          # line in the defaults section. Frontends and backends are named apart
          # (fe_, be_) because HAProxy 3.3+ refuses a frontend and backend with the
          # same name.
          frontend fe_mqtt
            bind :18883 ssl crt /secrets/tls.pem
            tcp-request connection reject unless { src 10.42.0.0/16 10.0.100.100 10.0.100.101 10.0.100.102 }
            default_backend be_mosquitto

          frontend fe_postgres
            bind :15432 ssl crt /secrets/tls.pem
            tcp-request connection reject unless { src 10.42.0.0/16 10.0.100.100 10.0.100.101 10.0.100.102 }
            default_backend be_postgres

          frontend fe_go2rtc
            bind :11984 ssl crt /secrets/tls.pem
            tcp-request connection reject unless { src 10.42.0.0/16 10.0.100.100 10.0.100.101 10.0.100.102 }
            default_backend be_go2rtc

          # Liveness for Consul (the service check below), so an instance that is
          # down drops out of the hub-bridge.service.home answer. Loopback only; the
          # sidecar exposes just this one path.
          frontend fe_health
            mode http
            bind 127.0.0.1:8404
            monitor-uri /healthz

          # The Connect sidecar's local listeners (the upstreams below).
          backend be_mosquitto
            server hub 127.0.0.1:1883

          backend be_postgres
            server hub 127.0.0.1:5432

          backend be_go2rtc
            server hub 127.0.0.1:1984
        EOF
        destination = "local/haproxy.cfg"
        change_mode = "restart"
      }

      resources {
        cpu    = 100
        memory = 96
      }
    }

    service {
      name = "hub-bridge"
      # The in-namespace port the health check below targets (a Connect service
      # cannot carry a TCP check, so the check is HTTP, exposed through the sidecar).
      port = 8404

      meta {
        envoy_metrics_port = "${NOMAD_HOST_PORT_envoy_metrics}"
      }

      connect {
        sidecar_service {
          proxy {
            upstreams {
              destination_name = "mosquitto"
              local_bind_port  = 1883
            }

            upstreams {
              destination_name = "postgres"
              local_bind_port  = 5432
            }

            upstreams {
              destination_name = "go2rtc"
              local_bind_port  = 1984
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
        name     = "http"
        interval = "10s"
        timeout  = "2s"
        expose   = true
      }
    }
  }
}
