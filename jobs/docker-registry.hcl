job "docker-registry" {
  datacenters = ["dc1"]
  type        = "service"

  ui {
    description = "A stateless, highly scalable server for storing and distributing container images"
    link {
      label = "Upstream"
      url   = "https://distribution.github.io/distribution/"
    }
    link {
      label = "GitHub"
      url   = "https://github.com/distribution/distribution"
    }
    link {
      label = "Docker Hub"
      url   = "https://hub.docker.com/_/registry"
    }
  }

  # The registry terminates its own TLS on a static host port and is NOT behind
  # Traefik: `docker-registry.service.home` is resolved through Consul DNS, so it
  # is the registry's own node IP. The cert comes from Vault pki_int (role
  # `registry`, Nomad WI role `docker-registry`); nodes trust the home CA.
  #
  # Read-write registry for our own images. This is the one you `docker push` to
  # at docker-registry.service.home:5000 (the registry's standard port, so image
  # refs carry it).
  group "private" {
    network {
      mode = "bridge"

      dns {
        servers = ["172.17.0.1"]
      }

      port "https" { static = 5000 }
    }

    task "server" {
      driver = "docker"

      config {
        image = "registry:3.1.4"

        cap_drop     = ["all"]
        security_opt = ["no-new-privileges=true"]

        volumes = [
          "local/config.yml:/etc/distribution/config.yml:ro",
          "/clusterdata/docker-registry:/var/lib/registry:rw",
        ]
      }

      resources {
        cpu    = 100
        memory = 512
      }

      env {
        # No OTLP collector here.
        OTEL_TRACES_EXPORTER = "none"
      }

      # pki_int/issue/registry signs only the two registry hostnames.
      vault {
        role = "docker-registry"
      }

      # Leaf, issuing CA and key in one PEM (pkiCert issues once per template,
      # so a single file keeps cert and key paired). The registry loads it as both
      # `certificate` and `key`. pkiCert re-issues at 90% of the 100d ttl; the
      # registry can't hot-reload a cert, so a renewal restarts the task.
      template {
        data                 = <<-EOF
          {{- with pkiCert "pki_int/issue/registry" "common_name=docker-registry.service.home" "ttl=2400h" }}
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
        data          = <<-EOF
          version: 0.1
          http:
            addr: 0.0.0.0:5000
            host: https://docker-registry.service.home:5000
            tls:
              certificate: /secrets/tls.pem
              key: /secrets/tls.pem
            headers:
              X-Content-Type-Option: [nosniff]
          log:
            level: info
            fields:
              service: registry
          storage:
            cache:
              blobdescriptor: inmemory
            filesystem:
              rootdirectory: /var/lib/registry
            delete:
              enabled: true
        EOF
        destination   = "local/config.yml"
        change_mode   = "signal"
        change_signal = "SIGHUP"
        env           = false
      }
    }

    service {
      name = "docker-registry"
      port = "https"

      check {
        type            = "http"
        protocol        = "https"
        tls_skip_verify = true
        path            = "/v2/_catalog"
        interval        = "10s"
        timeout         = "2s"
      }
    }
  }
}
