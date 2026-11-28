job "rtl433" {
  datacenters = ["dc1"]
  type        = "service"

  ui {
    description = "Decodes radio transmissions from devices on the ISM bands"
    link {
      label = "GitHub"
      url   = "https://github.com/merbanan/rtl_433"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/r/hertzg/rtl_433"
    }
  }

  constraint {
    attribute = "${meta.has_rtl433}"
    operator  = "="
    value     = "true"
  }

  group "rtl433" {
    network {
      mode = "bridge"

      port "envoy_metrics" { to = 9102 }
    }

    task "server" {
      driver = "docker"

      config {
        # Locally built from falconindy/rtl_433@mqtt-dead-broker-detection: fixes
        # the MQTT client hanging forever on a broker that accepts the TCP
        # connection but never answers (e.g. Envoy with no route to mosquitto
        # after a cluster reboot). Rebuild with ~/code/rtl_433/Dockerfile.local.
        # The commented upstream image below is still tracked by Renovate, so a
        # PR bumping it means a new release -- switch back once it has the fix.
        # image = "hertzg/rtl_433:25.12-alpine-linux_amd64"
        image = "docker-registry.service.home:5000/rtl_433:25.12-mqttfix"

        args = [
          "-c", "${NOMAD_TASK_DIR}/rtl_433.conf",
          "-C", "si",
          "-F", "log",
        ]

        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        devices = [
          {
            host_path      = "/dev/bus/usb",
            container_path = "/dev/bus/usb",
          },
        ]
      }

      vault {}

      template {
        data        = <<-EOF
          {{ with (secret "kv/data/default/rtl433").Data.data }}
            output mqtt://mosquitto.virtual.home,user=rtl_433,pass={{ .mqtt_password }},events=rtl_433[/model][/id]
          {{ end }}
        EOF
        destination = "local/rtl_433.conf"
      }

      resources {
        cpu    = 100
        memory = 64
      }

      env {
        TZ = "America/New_York"
      }
    }

    service {
      name = "rtl433"

      meta {
        envoy_metrics_port = "${NOMAD_HOST_PORT_envoy_metrics}"
      }

      connect {
        sidecar_service {
          proxy {
            transparent_proxy {}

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
    }
  }
}
