# ── Global proxy defaults ────────────────────────────────────────────────────
# Besides silencing the 404 noise described below, this sets
# envoy_prometheus_bind_addr so every sidecar exposes its metrics on 9102
# without each job repeating that in its own proxy.config block. Jobs that run
# a second sidecar on a non-default port (deluge, zwave-js) still set their own
# override locally.
#
# The entry's mere existence also matters: the Connect/Envoy bootstrap path
# fetches GET /v1/config/proxy-defaults/global on every sidecar setup, and with
# no entry present Consul logs that miss as an ERROR ("Config entry not found
# for proxy-defaults / global") on a loop. Creating the entry turns those 404s
# into 200s and silences the noise.
#
# This is a mesh config entry, the same category as the intentions alongside it.
resource "consul_config_entry" "proxy_defaults" {
  kind = "proxy-defaults"
  name = "global"

  # Consul's API normalizes a proxy-defaults entry by adding these four empty
  # sub-objects on read-back. Set them explicitly so config_json matches what
  # Consul returns — otherwise every plan shows a perpetual in-place diff trying
  # to strip them, and Consul re-adds them on the next read.
  config_json = jsonencode({
    AccessLogs       = {}
    Expose           = {}
    MeshGateway      = {}
    TransparentProxy = {}
    Config = {
      envoy_prometheus_bind_addr = "0.0.0.0:9102"
    }
  })
}

# ── Service intentions (the mesh's L4 authorization) ─────────────────────────
# The Connect mesh is default-deny: the `*` destination below denies `*` at
# precedence 5, and every allowed edge is an explicit higher-precedence source.
# These were previously applied out of band with `consul config write`; they now
# live here so the authz graph is version-controlled and drift-detected. Adopt
# the live entries with `tofu import` (see tofu/README.md) — a fresh apply would
# otherwise try to create them and clash with what's running.
#
# Keyed by destination service; each value is the ordered list of sources that
# may reach it. Order matches what's live to keep diffs quiet. `type = "consul"`
# is the only source type here (set explicitly so it doesn't drift against the
# server default). Add an edge with a source; add a destination with a key.
#
# `precedence` is Consul-computed (see the dynamic block) but the provider models
# it as plain-optional rather than computed, so leaving it unset makes every plan
# try to reset the imported value to 0. We set it to what Consul will compute so
# state matches and plans stay clean.
locals {
  intentions = {
    "*" = [
      { name = "prometheus", action = "allow" },
      { name = "traefik", action = "allow" },
      { name = "*", action = "deny" },
    ]
    "deluge" = [
      { name = "radarr", action = "allow" },
      { name = "sonarr", action = "allow" },
    ]
    "deluge-inbound" = [
      { name = "traefik-ingress", action = "allow" },
    ]
    "go2rtc" = [
      # hub-bridge: the transitional TLS front door for k3s pods (item 0.5); it is
      # a plain mesh consumer of each hub, so nothing about the hubs changes.
      { name = "hub-bridge", action = "allow" },
      { name = "homeassistant", action = "allow" },
      { name = "maramon", action = "allow" },
    ]
    "homeassistant" = [
      { name = "homeassistant-mcp", action = "allow" },
      { name = "traefik-ingress", action = "allow" },
    ]
    "jackett" = [
      { name = "radarr", action = "allow" },
      { name = "sonarr", action = "allow" },
    ]
    "jellyfin" = [
      { name = "radarr", action = "allow" },
      { name = "sonarr", action = "allow" },
    ]
    "mosquitto" = [
      { name = "hub-bridge", action = "allow" },
      { name = "homeassistant", action = "allow" },
      { name = "maramon", action = "allow" },
      { name = "mqtt-explorer", action = "allow" },
      { name = "rtl433", action = "allow" },
      { name = "teslamate", action = "allow" },
    ]
    "nut" = [
      { name = "homeassistant", action = "allow" },
    ]
    "immich" = [
      { name = "traefik-ingress", action = "allow" },
    ]
    "pocket-id" = [
      { name = "traefik-ingress", action = "allow" },
    ]
    "postgres" = [
      { name = "hub-bridge", action = "allow" },
      { name = "grafana", action = "allow" },
      { name = "homeassistant", action = "allow" },
      { name = "pocket-id", action = "allow" },
      { name = "teslamate", action = "allow" },
    ]
    "prometheus" = [
      { name = "grafana", action = "allow" },
    ]
    "victorialogs" = [
      { name = "grafana", action = "allow" },
      { name = "vector", action = "allow" },
    ]
    "zwave-ws" = [
      { name = "homeassistant", action = "allow" },
    ]
  }
}

resource "consul_config_entry_service_intentions" "this" {
  for_each = local.intentions

  name = each.key

  dynamic "sources" {
    for_each = each.value
    content {
      name   = sources.value.name
      type   = "consul"
      action = sources.value.action

      # Reproduce Consul's server-side precedence so the plan doesn't perpetually
      # want to zero it out (the provider marks this optional, not computed). Rule
      # (OSS, default namespace): max is 9 for an exact destination and 6 for the
      # "*" destination; subtract 1 when the source itself is the "*" wildcard.
      precedence = (each.key == "*" ? 6 : 9) - (sources.value.name == "*" ? 1 : 0)
    }
  }
}
