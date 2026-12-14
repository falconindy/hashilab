const CONSUL_ADDR = "https://consul.service.home:8501";
const NOMAD_ADDR = "https://nomad.service.home:4646";
const PROM_ADDR = "https://prometheus.i.falconindy.com";
// The tiles come from the cluster's IngressRoutes, listed through a read-only Kubernetes API proxy that
// the same nginx serves under /k8s/ (k8s/apps/static-www): the browser cannot call the API server itself.
// A route is a tile when it carries TILE_ANNOTATION; the others tell the page how to link and how to
// judge health (see tilesFromRoutes).
const K8S_API = "/k8s";
const TILE_ANNOTATION = "lab.home/dashboard";
const TILE_REFRESH_MS = 30000;
// The front-door routes of services that still run on Nomad all point at this Service.
const NOMAD_FRONT_DOOR_SERVICE = "nomad-traefik";
// Headlamp signs in from its .i.falconindy.com name only, so links use that one.
const HEADLAMP_ADDR = "https://headlamp.i.falconindy.com";
const HEADLAMP_CLUSTER = "main";

// A tile per annotated IngressRoute. Pure (no DOM, no network) so it can be tested against a real list.
//   url       the route's `.i.falconindy.com` host (else its first host) plus the optional
//             `lab.home/dashboard-uri`; the host's first label is the tile's name.
//   kind      "nomad" if the route forwards to the front door's Nomad Traefik, else "k8s".
//   workload  (k8s) the Deployment: `lab.home/dashboard-workload`, else the route's Service name. Its
//             namespace is the Service's. Health and the Headlamp link both use it.
//   nomadJob  (nomad) `lab.home/dashboard-nomad-job`, for the link to the Nomad UI; absent for services
//             that are not Nomad jobs (the NAS).
function tilesFromRoutes(items) {
  const tiles = [];
  for (const item of items ?? []) {
    const ann = item.metadata?.annotations ?? {};
    if (ann[TILE_ANNOTATION] !== "true") continue;
    const routes = item.spec?.routes ?? [];
    const hosts = routes.flatMap((r) =>
      [...(r.match ?? "").matchAll(/Host\(`([^`]+)`\)/g)].map((m) => m[1]),
    );
    const host = hosts.find((h) => h.endsWith(".i.falconindy.com")) ?? hosts[0];
    if (!host) continue;
    const service = routes.flatMap((r) => r.services ?? [])[0];
    const ns = item.metadata.namespace;
    const nomad = service?.name === NOMAD_FRONT_DOOR_SERVICE;
    tiles.push({
      key: `${ns}/${item.metadata.name}`,
      name: host.split(".")[0],
      url: `https://${host}${ann[`${TILE_ANNOTATION}-uri`] ?? ""}`,
      kind: nomad ? "nomad" : "k8s",
      namespace: service?.namespace ?? ns,
      workload: nomad
        ? null
        : (ann[`${TILE_ANNOTATION}-workload`] ?? service?.name ?? null),
      nomadJob: nomad ? (ann[`${TILE_ANNOTATION}-nomad-job`] ?? null) : null,
    });
  }
  return tiles.sort((x, y) => x.name.localeCompare(y.name));
}

// Health from Prometheus, which the page already polls: a k3s workload by its Deployment's replicas, a
// Nomad service by the worst of its Consul checks (the consul-exporter in the Prometheus pod).
// "unknown" is what a tile shows when Prometheus has no answer for it; it is never shown as healthy.
function tileStatus(tile, health) {
  if (!health) return "unknown";
  if (tile.kind === "nomad") return health.consul.get(tile.name) ?? "unknown";
  const d = health.k8s.get(`${tile.namespace}/${tile.workload}`);
  if (!d || d.desired == null || d.available == null) return "unknown";
  if (d.desired === 0) return "unknown";
  if (d.available === 0) return "critical";
  return d.available < d.desired ? "warning" : "passing";
}

function healthFromVectors(available, desired, consul) {
  const k8s = new Map();
  for (const s of available)
    k8s.set(`${s.metric.namespace}/${s.metric.deployment}`, {
      available: Number(s.value[1]),
    });
  for (const s of desired) {
    const key = `${s.metric.namespace}/${s.metric.deployment}`;
    k8s.set(key, { ...(k8s.get(key) ?? {}), desired: Number(s.value[1]) });
  }
  const rank = { passing: 0, warning: 1, critical: 2 };
  const worst = new Map();
  for (const s of consul) {
    const status = s.metric.status;
    if (!(status in rank)) continue;
    const name = s.metric.service_name;
    if (!worst.has(name) || rank[status] > rank[worst.get(name)])
      worst.set(name, status);
  }
  return { k8s, consul: worst };
}

async function promVector(query) {
  const res = await fetch(
    `${PROM_ADDR}/api/v1/query?query=${encodeURIComponent(query)}`,
  );
  if (!res.ok) throw new Error(`Prometheus HTTP ${res.status}`);
  return (await res.json()).data.result;
}

function headlampDeploymentUrl(namespace, name) {
  return `${HEADLAMP_ADDR}/c/${HEADLAMP_CLUSTER}/deployments/${encodeURIComponent(namespace)}/${encodeURIComponent(name)}`;
}

let tilesData = [];
let tileHealth = null;
let alertsData = [];
let areTilesLoaded = false;

function init() {
  watchTiles();
  watchAlerts();
  watchInfra();
  watchVersions();
  initTabs();
}

function setActiveTab(tab) {
  document.querySelectorAll(".tab").forEach((b) => {
    const active = b.dataset.tab === tab;
    b.classList.toggle("active", active);
    b.setAttribute("aria-selected", active ? "true" : "false");
  });
  document
    .getElementById("tab-services")
    .classList.toggle("hidden", tab !== "services");
  document
    .getElementById("tab-infra")
    .classList.toggle("hidden", tab !== "infra");
  // The search box filters service cards, which only exist on the services
  // tab. visibility (not display) so hiding it doesn't change .header's row
  // height and shift everything else in the app bar — see .search-hidden.
  document
    .getElementById("search-container")
    .classList.toggle("search-hidden", tab !== "services");
  if (location.hash.slice(1) !== tab) {
    location.hash = tab;
  }
}

function initTabs() {
  document.querySelectorAll(".tab").forEach((btn) => {
    btn.addEventListener("click", () => setActiveTab(btn.dataset.tab));
  });

  window.addEventListener("hashchange", () => {
    const tab = location.hash.slice(1);
    if (tab === "infra" || tab === "services") setActiveTab(tab);
  });

  const initialTab = location.hash.slice(1);
  if (initialTab === "infra" || initialTab === "services") {
    setActiveTab(initialTab);
  }
}

// Prometheus's /api/v1/alerts has no blocking-query support (unlike Consul),
// so this polls on a timer instead of long-polling. Deliberately independent
// of the tiles: the banner should render as soon as it has data, and a
// Prometheus outage should never block the service tiles.
async function watchAlerts() {
  while (true) {
    try {
      const res = await fetch(`${PROM_ADDR}/api/v1/alerts`);
      if (res.ok) {
        const body = await res.json();
        alertsData = (body.data?.alerts || []).filter(
          (a) => a.state === "firing" || a.state === "pending",
        );
        renderAlerts();
      }
    } catch (err) {
      console.error("Alerts watch error:", err);
    }
    await new Promise((r) => setTimeout(r, 20000));
  }
}

function formatDuration(ms) {
  const s = Math.max(0, Math.floor(ms / 1000));
  const d = Math.floor(s / 86400);
  const h = Math.floor((s % 86400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (d > 0) return `${d}d ${h}h`;
  if (h > 0) return `${h}h ${m}m`;
  if (m > 0) return `${m}m`;
  return `${s}s`;
}

function renderAlerts() {
  const container = document.getElementById("alerts");
  if (!container) return;

  // Firing alerts sort ahead of pending ones (pending is a quieter,
  // not-yet-actionable tier), then by severity, then by duration
  // descending (oldest activeAt first) as a stable tiebreaker: unlike
  // relying on whatever order the API returns, an alert's relative age
  // only moves in one direction, so same-tier rows don't reshuffle
  // between polls with nothing having actually changed.
  const stateRank = { firing: 0, pending: 1 };
  const severityRank = { critical: 0, warning: 1 };
  const activeAtMs = (a) =>
    a.activeAt ? new Date(a.activeAt).getTime() : Infinity;
  const sorted = [...alertsData].sort((a, b) => {
    const stateDiff = (stateRank[a.state] ?? 2) - (stateRank[b.state] ?? 2);
    if (stateDiff !== 0) return stateDiff;
    const severityDiff =
      (severityRank[a.labels?.severity] ?? 2) -
      (severityRank[b.labels?.severity] ?? 2);
    if (severityDiff !== 0) return severityDiff;
    return activeAtMs(a) - activeAtMs(b);
  });

  container.classList.toggle("hidden", sorted.length === 0);
  container.innerHTML = sorted
    .map((a) => {
      const isPending = a.state === "pending";
      const cls = isPending
        ? "pending"
        : a.labels?.severity === "warning"
          ? "warning"
          : "critical";
      const text = a.annotations?.summary || a.labels?.alertname || "Alert";
      // activeAt marks when the condition first became true and doesn't
      // reset on the pending->firing transition, so this is how long the
      // condition itself has been true, not just how long it's been firing.
      const duration = a.activeAt
        ? formatDuration(Date.now() - new Date(a.activeAt).getTime())
        : null;
      const suffix = [isPending ? "pending" : null, duration]
        .filter(Boolean)
        .join(" · ");
      return `<div class="alert-row ${cls}"><span class="alert-text">${text}</span>${suffix ? `<span class="alert-duration">${suffix}</span>` : ""}</div>`;
    })
    .join("");
}

// Cert types sourced from probe_ssl_earliest_cert_expiry (absolute unix
// timestamps, from the blackbox tls_connect probe) vs. the consul/nomad agent
// metrics, which are already seconds-remaining gauges. Both kinds get
// normalized to seconds-remaining in loadInfra().
// All four of these are issued by vault-agent with ttl=45d and renewed at
// the global lease_renewal_threshold = 0.667 (os/etc/vault-agent.d/agent.hcl.j2),
// i.e. vault-agent should renew each one while ~1/3 of the 45d ttl (~15d)
// still remains. Less than that means a renewal that should already have
// happened hasn't.
const VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS = 45 * 86400 * (1 - 0.667);

// traefik-ingress's Let's Encrypt resolver (jobs/traefik-ingress.hcl)
// requests certificatesDuration = 1080 (45d). On Traefik v3.7's
// getCertificateRenewDurations (pkg/provider/acme/provider.go), a 45d cert
// falls in the ">= 30 days" bucket: Traefik doesn't even attempt renewal
// until 10 days remain, retrying every 12h. The 14d default below would
// flag "warning" 4 days before Traefik has tried anything — mirror
// VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS above and only warn once Traefik's
// own renewal window has opened.
const TRAEFIK_ACME_RENEWAL_THRESHOLD_SECONDS = 10 * 86400;

// The internal Traefik's *.service.home wildcard (jobs/traefik.hcl) is a
// ttl=2400h (100d) pkiCert rendered by Nomad's template runner, which
// re-issues at consul-template's default VaultLeaseRenewalThreshold of 0.9
// (Nomad doesn't expose it) — i.e. with ~10d left.
const NOMAD_PKICERT_RENEWAL_THRESHOLD_SECONDS = 100 * 86400 * (1 - 0.9);

// The k3s Traefik's *.i.falconindy.com wildcard is a Let's Encrypt certificate that cert-manager
// issues (k8s/platform/traefik-internal/i-wildcard.yaml). It sets no `renewBefore`, so
// cert-manager's default applies: renew with a third of the 90d lifetime left, i.e. 30d. Less
// than that means a renewal that should already have happened hasn't.
const CERT_MANAGER_RENEWAL_THRESHOLD_SECONDS = 30 * 86400;

const CERT_TYPES = [
  {
    // Probed (prometheus.yaml's tls-expiration-consul job), not read from the agent's
    // metrics: those need a Consul token, which a Prometheus on k3s will not have.
    key: "consul",
    label: "Consul",
    probeJob: "consul-tls",
    warnThresholdSeconds: VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS,
  },
  {
    key: "nomad",
    label: "Nomad",
    query: "nomad_agent_tls_cert_expiration_seconds",
    warnThresholdSeconds: VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS,
  },
  {
    // Probed (prometheus.yaml's tls-expiration job) rather than
    // file-watched, so this is the cert Vault is actually serving -- a
    // vault-agent render whose `systemctl reload vault` didn't take still
    // shows up here as the old cert.
    key: "vault",
    label: "Vault",
    probeJob: "vault",
    warnThresholdSeconds: VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS,
  },
  {
    // Same vault-agent ttl=45d/0.667 lease as the three types above (see
    // os/etc/vault-agent.d/omada-controller.tpl); lives on the bastion (dc2)
    // and is probed the same way as Vault.
    key: "omadaController",
    label: "Omada Controller",
    probeJob: "omada-controller",
    warnThresholdSeconds: VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS,
  },
];

// The CA cert for each PKI issuing mount, rendered to disk by
// the Vault Secrets Operator (see k8s/platform/observability/x509-exporter.yaml)
// and watched by x509-exporter under /certs/trust.
const PKI_MOUNTS = [
  { key: "pki", label: "pki", filepath: "/certs/trust/pki.pem" },
  { key: "pki_int", label: "pki_int", filepath: "/certs/trust/pki_int.pem" },
  {
    key: "pki_int_internal",
    label: "pki_int_internal",
    filepath: "/certs/trust/pki_int_internal.pem",
  },
  {
    key: "pki_int_connect",
    label: "pki_int_connect",
    filepath: "/certs/trust/pki_int_connect.pem",
  },
];

// Traefik's three wildcard certs, all read off its own
// traefik_tls_certs_not_after metric:
//  - internal: *.service.home, which each jobs/traefik.hcl instance issues
//    for itself straight from pki_int, so it's broken out per instance —
//    one instance failing to renew is exactly what this is here to catch.
//  - public: *.falconindy.com, Let's Encrypt. The public edge on k3s serves the one
//    cert-manager issues (job k3s-ingress-public); until the Nomad edge is retired, its
//    own wildcard (job traefik-ingress, Cloudflare DNS-01) is a second row, and the
//    worst of the two is shown. When that job goes away its series do too.
//  - k3s: *.i.falconindy.com, which cert-manager issues once and both k3s
//    Traefik pods serve (the same serial), so it is one row: the worst pod,
//    in case one has not yet picked up a renewed Secret.
// Traefik never deletes a replaced cert's tls_certs_not_after series (one per
// serial), so after an in-process renewal the old serial keeps exporting its
// old expiry until restart. Take the newest serial per instance; for the
// public cert, the Math.min in loadInfra() then picks the worst instance.
const INTERNAL_WILDCARD_QUERY =
  'max by (instance, host) (traefik_tls_certs_not_after{job="traefik", cn="*.service.home"}) - time()';
const PUBLIC_WILDCARD_QUERY =
  'max by (instance) (traefik_tls_certs_not_after{job=~"traefik-ingress|k3s-ingress-public"}) - time()';
const K3S_WILDCARD_QUERY =
  'max by (instance) (traefik_tls_certs_not_after{job="k3s-traefik", cn="*.i.falconindy.com"}) - time()';

let infraData = {
  uptime: [],
  certs: {},
  pki: {},
  internalWildcard: [],
  publicWildcard: null,
  k3sWildcard: null,
};

async function promQuery(query) {
  const res = await fetch(
    `${PROM_ADDR}/api/v1/query?query=${encodeURIComponent(query)}`,
  );
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  const body = await res.json();
  return body.data?.result || [];
}

// Prometheus has no blocking-query support, same constraint as watchAlerts,
// so this polls on a timer too.
async function watchInfra() {
  while (true) {
    try {
      await loadInfra();
      renderInfra();
    } catch (err) {
      console.error("Infra watch error:", err);
    }
    await new Promise((r) => setTimeout(r, 20000));
  }
}

async function loadInfra() {
  const [
    boot,
    x509,
    probeCerts,
    internalWildcardRows,
    publicWildcardRows,
    k3sWildcardRows,
    ...certResults
  ] = await Promise.all([
    promQuery("node_boot_time_seconds"),
    promQuery("x509_cert_not_after"),
    promQuery("probe_ssl_earliest_cert_expiry"),
    promQuery(INTERNAL_WILDCARD_QUERY),
    promQuery(PUBLIC_WILDCARD_QUERY),
    promQuery(K3S_WILDCARD_QUERY),
    ...CERT_TYPES.filter((t) => t.query).map((t) => promQuery(t.query)),
  ]);
  const now = Date.now() / 1000;

  infraData.internalWildcard = internalWildcardRows
    .map((r) => ({ host: r.metric.host, seconds: Number(r.value[1]) }))
    .sort((a, b) => a.host.localeCompare(b.host));
  infraData.publicWildcard = publicWildcardRows.length
    ? Math.min(...publicWildcardRows.map((r) => Number(r.value[1])))
    : null;
  infraData.k3sWildcard = k3sWildcardRows.length
    ? Math.min(...k3sWildcardRows.map((r) => Number(r.value[1])))
    : null;

  infraData.uptime = boot
    .map((r) => ({
      host: r.metric.instance,
      uptimeSeconds: now - Number(r.value[1]),
    }))
    .sort((a, b) => a.host.localeCompare(b.host));

  let queryResultIdx = 0;
  for (const type of CERT_TYPES) {
    let rows;
    if (type.query) {
      rows = certResults[queryResultIdx++].map((r) => ({
        host: r.metric.host,
        seconds: Number(r.value[1]),
      }));
    } else if (type.probeJob) {
      // The tls-expiration job (prometheus.yaml) labels each target
      // with its Consul node as `host`; instance (ip:port) is the fallback.
      rows = probeCerts
        .filter((r) => r.metric.job === type.probeJob)
        .map((r) => ({
          host: r.metric.host ?? r.metric.instance,
          seconds: Number(r.value[1]) - now,
        }));
    }
    infraData.certs[type.key] = rows.sort((a, b) =>
      a.host.localeCompare(b.host),
    );
  }

  infraData.pki = {};
  for (const mount of PKI_MOUNTS) {
    const row = x509.find((r) => r.metric.filepath === mount.filepath);
    infraData.pki[mount.key] = row ? Number(row.value[1]) - now : null;
  }
}

// Default mirrors the 14d threshold used by the CertExpiringSoon/
// *CertExpiringSoon Prometheus alerts (prometheus.yaml); cert types
// renewed by vault-agent pass VAULT_AGENT_RENEWAL_THRESHOLD_SECONDS instead,
// so "warning" lines up with a renewal that should already have fired.
// Below 3d is always critical regardless of type — no automatic renewal
// leaves that much margin.
function classifyExpiry(seconds, warnThresholdSeconds = 14 * 86400) {
  if (seconds === null || seconds === undefined || Number.isNaN(seconds))
    return "unknown";
  if (seconds < 3 * 86400) return "critical";
  if (seconds < warnThresholdSeconds) return "warning";
  return "passing";
}

function formatExpiry(seconds) {
  if (seconds === null || seconds === undefined || Number.isNaN(seconds))
    return "no data";
  if (seconds <= 0) return `expired ${formatDuration(-seconds * 1000)} ago`;
  const days = seconds / 86400;
  if (days >= 365) return `${(days / 365).toFixed(1)}y (${Math.round(days)}d)`;
  if (days >= 1) return `${Math.round(days)}d`;
  return formatDuration(seconds * 1000);
}

function expiryChip(seconds, warnThresholdSeconds) {
  const cls = classifyExpiry(seconds, warnThresholdSeconds);
  return `<span class="expiry-chip ${cls}"><span class="dot"></span>${formatExpiry(seconds)}</span>`;
}

function renderInfra() {
  renderUptime();
  renderCertTypes();
  renderPkiMounts();
  renderTraefikCerts();
}

function renderUptime() {
  const container = document.getElementById("uptime-list");
  if (!infraData.uptime.length) {
    container.innerHTML = `<p class="infra-loading">No uptime data</p>`;
    return;
  }
  container.innerHTML = infraData.uptime
    .map(
      (row) => `
        <div class="info-card uptime-row">
          <span class="host">${row.host}</span>
          <span class="uptime-value">${formatDuration(row.uptimeSeconds * 1000)}</span>
        </div>
      `,
    )
    .join("");
}

// Periodic re-render replaces these <details> wholesale, which would reset
// every expanded dropdown to closed on each 20s poll — capture which keys
// are open beforehand and reapply after, so an admin mid-triage doesn't get
// the breakout yanked shut under them.
function preserveOpenDetails(container) {
  const open = new Set();
  container.querySelectorAll("details[open]").forEach((d) => {
    if (d.dataset.certKey) open.add(d.dataset.certKey);
  });
  return open;
}

function restoreOpenDetails(container, openKeys) {
  container.querySelectorAll("details").forEach((d) => {
    if (d.dataset.certKey && openKeys.has(d.dataset.certKey)) {
      d.open = true;
    }
  });
}

function renderCertTypes() {
  const container = document.getElementById("cert-types");
  const openKeys = preserveOpenDetails(container);
  container.innerHTML = CERT_TYPES.map((type) => {
    const rows = infraData.certs[type.key] || [];
    return certTypeCardHtml(
      type.key,
      type.label,
      rows,
      type.warnThresholdSeconds,
    );
  }).join("");
  restoreOpenDetails(container, openKeys);
}

// Shared by renderCertTypes and renderTraefikCerts. `key` is a stable
// identifier for open-state tracking across re-renders; `name` is the
// fully-formatted summary label.
function certTypeCardHtml(key, name, rows, warnThresholdSeconds) {
  // rows is sorted by hostname (for the breakout below), so the earliest
  // (soonest-expiring) live entry for the rollup chip has to be found by
  // value rather than assumed to be rows[0].
  const earliest = rows.reduce(
    (min, r) => (min === null || r.seconds < min.seconds ? r : min),
    null,
  );
  const breakout = certBreakoutRows(rows, warnThresholdSeconds);
  return `
    <details class="info-card cert-type-card" data-cert-key="${key}">
      <summary>
        <span class="cert-type-name">${name}</span>
        <span class="cert-type-summary-right">
          ${expiryChip(earliest?.seconds, warnThresholdSeconds)}
          <svg class="chevron" width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M7.41 8.59L12 13.17l4.59-4.58L18 10l-6 6-6-6z" />
          </svg>
        </span>
      </summary>
      <div class="cert-breakout">${breakout || `<p class="infra-loading">No hosts reporting</p>`}</div>
    </details>
  `;
}

function renderPkiMounts() {
  const container = document.getElementById("pki-mounts");
  container.innerHTML = PKI_MOUNTS.map(
    (mount) => `
      <div class="info-card pki-row">
        <span class="mount-name">${mount.label}</span>
        ${expiryChip(infraData.pki[mount.key])}
      </div>
    `,
  ).join("");
}

function certBreakoutRows(rows, warnThresholdSeconds) {
  return rows
    .map(
      (row) => `
        <div class="cert-breakout-row">
          <span class="host">${row.host}</span>
          ${expiryChip(row.seconds, warnThresholdSeconds)}
        </div>
      `,
    )
    .join("");
}

function renderTraefikCerts() {
  const container = document.getElementById("traefik-certs");
  if (!container) return;

  const openKeys = preserveOpenDetails(container);
  const wildcardRows =
    infraData.publicWildcard === null
      ? []
      : [{ host: "falconindy.com", seconds: infraData.publicWildcard }];
  const k3sWildcardRows =
    infraData.k3sWildcard === null
      ? []
      : [{ host: "i.falconindy.com", seconds: infraData.k3sWildcard }];

  container.innerHTML = [
    certTypeCardHtml(
      "internalWildcard",
      "*.service.home",
      infraData.internalWildcard,
      NOMAD_PKICERT_RENEWAL_THRESHOLD_SECONDS,
    ),
    certTypeCardHtml(
      "publicWildcard",
      "*.falconindy.com",
      wildcardRows,
      TRAEFIK_ACME_RENEWAL_THRESHOLD_SECONDS,
    ),
    certTypeCardHtml(
      "k3sWildcard",
      "*.i.falconindy.com",
      k3sWildcardRows,
      CERT_MANAGER_RENEWAL_THRESHOLD_SECONDS,
    ),
  ].join("");
  restoreOpenDetails(container, openKeys);
}

// ---- HashiCorp versions ----
// Running versions come straight from each product's own API (all readable
// without a token): Consul's LAN members carry `Tags.build`, Nomad's node list
// carries `Version`, and each Vault server reports `version` on the
// unauthenticated /v1/sys/health. Vault has no version metric and Consul's
// consul_version is servers-only, so Prometheus isn't a usable source here.
// The latest release comes from HashiCorp's releases API, which sends
// Access-Control-Allow-Origin: *. license_class=oss is required: without it,
// Vault's /latest can be an enterprise build like 2.2.1+ent.hsm.fips1403.
const RELEASES_API = "https://api.releases.hashicorp.com/v1/releases";
const VERSION_PRODUCTS = [
  { key: "nomad", label: "Nomad" },
  { key: "consul", label: "Consul" },
  { key: "vault", label: "Vault" },
];
// Releases land every few weeks; there's no point hitting the API on every
// running-version poll. A failed fetch retries sooner, keeping the last good
// value in the meantime.
const LATEST_REFRESH_MS = 60 * 60 * 1000;
const LATEST_RETRY_MS = 5 * 60 * 1000;

let versionData = { running: {}, latest: {} };
let nextLatestFetch = 0;

async function fetchJson(url) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  return res.json();
}

async function loadConsulVersions() {
  const members = await fetchJson(`${CONSUL_ADDR}/v1/agent/members`);
  return (
    members
      // Serf status 1 = alive; a left/failed member would only show a stale
      // version.
      .filter((m) => m.Status === 1)
      // build is "<version>:<short sha>"
      .map((m) => ({ host: m.Name, version: m.Tags?.build?.split(":")[0] }))
  );
}

async function loadNomadVersions() {
  const nodes = await fetchJson(`${NOMAD_ADDR}/v1/nodes`);
  return nodes
    .filter((n) => n.Status !== "down")
    .map((n) => ({ host: n.Name, version: n.Version }));
}

// The Vault server certs carry each node's IP as a SAN but not
// <node>.node.home, so address each server the way the catalog registers it.
// The *code params make sys/health answer 200 regardless of HA/seal state, so
// a standby (429 by default) or sealed (503) node still reports its version.
// CORS comes from the listener's custom_response_headers
// (os/etc/vault.d/vault.hcl.j2), not sys/config/cors, which only the active
// node honors.
async function loadVaultVersions() {
  const instances = await fetchJson(`${CONSUL_ADDR}/v1/catalog/service/vault`);
  return Promise.all(
    instances.map(async (svc) => {
      const addr = svc.ServiceAddress || svc.Address;
      try {
        const health = await fetchJson(
          `https://${addr}:${svc.ServicePort}/v1/sys/health?standbycode=200&perfstandbycode=200&sealedcode=200&uninitcode=200`,
        );
        return { host: svc.Node, version: health.version };
      } catch (err) {
        console.error(`Vault version fetch failed for ${svc.Node}:`, err);
        return { host: svc.Node, version: null };
      }
    }),
  );
}

async function loadLatestVersions() {
  const results = await Promise.allSettled(
    VERSION_PRODUCTS.map((p) =>
      fetchJson(`${RELEASES_API}/${p.key}/latest?license_class=oss`),
    ),
  );
  let allOk = true;
  results.forEach((r, i) => {
    const key = VERSION_PRODUCTS[i].key;
    if (r.status === "fulfilled") {
      versionData.latest[key] = {
        version: r.value.version,
        // Not the API's url_changelog: for Vault it points at the
        // release/<minor>.x branch, whose CHANGELOG.md is never updated (only
        // main's is), so it shows notes for an older release.
        releaseNotes: `https://github.com/hashicorp/${key}/releases/tag/v${r.value.version}`,
        released: r.value.timestamp_created,
      };
    } else {
      allOk = false;
      console.error(`Latest ${key} version fetch failed:`, r.reason);
    }
  });
  nextLatestFetch = Date.now() + (allOk ? LATEST_REFRESH_MS : LATEST_RETRY_MS);
}

async function loadVersions() {
  const loaders = {
    nomad: loadNomadVersions,
    consul: loadConsulVersions,
    vault: loadVaultVersions,
  };
  // allSettled so one unreachable API doesn't blank the other products.
  const [results] = await Promise.all([
    Promise.allSettled(VERSION_PRODUCTS.map((p) => loaders[p.key]())),
    Date.now() >= nextLatestFetch ? loadLatestVersions() : null,
  ]);
  results.forEach((r, i) => {
    const key = VERSION_PRODUCTS[i].key;
    if (r.status === "fulfilled") {
      versionData.running[key] = r.value.sort((a, b) =>
        a.host.localeCompare(b.host),
      );
    } else {
      console.error(`Running ${key} version fetch failed:`, r.reason);
      versionData.running[key] = null;
    }
  });
}

// Running versions only change on an upgrade, so this polls slower than
// watchInfra.
async function watchVersions() {
  while (true) {
    try {
      await loadVersions();
      renderVersions();
    } catch (err) {
      console.error("Versions watch error:", err);
    }
    await new Promise((r) => setTimeout(r, 60000));
  }
}

// "2.1.0", "2.1.0+ent", "2.1.0-beta1" → [2, 1, 0]
function parseVersion(v) {
  return v
    .replace(/[-+].*/, "")
    .split(".")
    .map((n) => Number(n) || 0);
}

function compareVersions(a, b) {
  const pa = parseVersion(a);
  const pb = parseVersion(b);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const d = (pa[i] || 0) - (pb[i] || 0);
    if (d) return d;
  }
  return 0;
}

// Drift (nodes disagreeing) outranks "behind latest": the roles apt-install
// unpinned, so a node that missed an Ansible run silently falls behind the
// rest. A major/minor split is critical, a patch-only split a warning.
function classifyVersions(rows, latest) {
  const known = [...new Set(rows.map((r) => r.version).filter(Boolean))].sort(
    compareVersions,
  );
  if (!known.length) return { cls: "unknown", text: "no data", known };
  if (known.length > 1) {
    const lo = parseVersion(known[0]);
    const hi = parseVersion(known.at(-1));
    const minorSplit = lo[0] !== hi[0] || lo[1] !== hi[1];
    return { cls: minorSplit ? "critical" : "warning", text: "drift", known };
  }
  if (!latest) return { cls: "unknown", text: "latest unknown", known };
  if (compareVersions(known[0], latest.version) >= 0)
    return { cls: "passing", text: "current", known };
  return { cls: "warning", text: `${latest.version} available`, known };
}

function renderVersions() {
  const container = document.getElementById("versions");
  const openKeys = preserveOpenDetails(container);
  container.innerHTML = VERSION_PRODUCTS.map((p) =>
    versionCardHtml(p, versionData.running[p.key], versionData.latest[p.key]),
  ).join("");
  restoreOpenDetails(container, openKeys);
}

// Same <details> shell as certTypeCardHtml, so it shares that card's styling
// and open-state tracking (data-cert-key).
function versionCardHtml(product, rows, latest) {
  const status = rows
    ? classifyVersions(rows, latest)
    : { cls: "unknown", text: "unreachable", known: [] };
  const running =
    status.known.length > 1
      ? `${status.known[0]} – ${status.known.at(-1)}`
      : status.known[0] || "";

  const hostRows = (rows || [])
    .map((row) => {
      const behind =
        row.version &&
        latest &&
        compareVersions(row.version, latest.version) < 0;
      return `
        <div class="cert-breakout-row">
          <span class="host">${row.host}</span>
          <span class="version-value${behind ? " behind" : ""}">${row.version || "no data"}</span>
        </div>
      `;
    })
    .join("");
  const latestRow = latest
    ? `
        <div class="cert-breakout-row version-latest-row">
          <span class="host">latest release</span>
          <a class="version-value" href="${latest.releaseNotes}" target="_blank" rel="noopener"
             title="released ${new Date(latest.released).toLocaleDateString()}">${latest.version}</a>
        </div>
      `
    : "";

  return `
    <details class="info-card cert-type-card" data-cert-key="version-${product.key}">
      <summary>
        <span class="cert-type-name">${product.label}</span>
        <span class="cert-type-summary-right">
          <span class="version-value">${running}</span>
          <span class="expiry-chip ${status.cls}"><span class="dot"></span>${status.text}</span>
          <svg class="chevron" width="20" height="20" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M7.41 8.59L12 13.17l4.59-4.58L18 10l-6 6-6-6z" />
          </svg>
        </span>
      </summary>
      <div class="cert-breakout">${hostRows || `<p class="infra-loading">No hosts reporting</p>`}${latestRow}</div>
    </details>
  `;
}

// Tiles and their health refresh on a timer (the Consul long-poll is gone with Consul). The tile list
// and the health are fetched separately: the list needs the cluster, the health needs Prometheus, and
// either one failing must not take the other's tiles down.
async function refreshTiles() {
  const loader = document.getElementById("loader");
  try {
    const res = await fetch(
      `${K8S_API}/apis/traefik.io/v1alpha1/ingressroutes`,
    );
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    tilesData = tilesFromRoutes((await res.json()).items);
    areTilesLoaded = true;
  } catch (err) {
    console.error("Tile list error:", err);
    if (!areTilesLoaded) {
      loader.innerHTML = `Connection Failed: ${err.message}`;
      loader.classList.remove("hidden");
    }
  }
  try {
    const [available, desired, consul] = await Promise.all([
      promVector("kube_deployment_status_replicas_available"),
      promVector("kube_deployment_spec_replicas"),
      promVector("consul_health_service_status == 1"),
    ]);
    tileHealth = healthFromVectors(available, desired, consul);
  } catch (err) {
    console.error("Tile health error:", err);
    tileHealth = null;
  }
  if (areTilesLoaded) {
    loader.classList.add("hidden");
    render();
  }
}

function watchTiles() {
  refreshTiles();
  setInterval(refreshTiles, TILE_REFRESH_MS);
}

function render() {
  const container = document.getElementById("dashboard");
  const seen = new Set();

  for (const tile of tilesData) {
    const status = tileStatus(tile, tileHealth);
    let card = container.querySelector(
      `a.card[data-service-name="${tile.key}"]`,
    );

    if (!card) {
      card = document.createElement("a");
      card.setAttribute("data-service-name", tile.key);
      card.target = "_blank";
      container.appendChild(card);

      card.innerHTML = `
                <div class="status-indicator"></div>
                <span class="nomad-link hidden" title="Nomad job"></span>
                <span class="k8s-link hidden" title="Kubernetes workload (Headlamp)"></span>
                <span class="service-name"></span>
                <span class="service-url"></span>
                <div class="status-text">
                    <div class="dot"></div>
                    <span class="status-label"></span>
                </div>
            `;
    }

    const isHidden = card.classList.contains("hidden");

    card.className = `card ${status}`;
    if (isHidden) card.classList.add("hidden");

    card.href = tile.url;
    card.setAttribute("data-name", tile.name);

    card.querySelector(".service-name").textContent = tile.name;
    card.querySelector(".service-url").textContent = tile.url;

    const labels = {
      passing: "HEALTHY",
      warning: "DEGRADED",
      critical: "CRITICAL",
      unknown: "UNKNOWN",
    };
    card.querySelector(".status-label").textContent = labels[status];

    // One backend per tile: showing one icon retires the other.
    const nomadLink = card.querySelector(".nomad-link");
    const k8sLink = card.querySelector(".k8s-link");
    const nomadUrl = tile.nomadJob
      ? `${NOMAD_ADDR}/ui/jobs/${tile.nomadJob}@default`
      : null;
    const k8sUrl =
      tile.kind === "k8s" && tile.workload
        ? headlampDeploymentUrl(tile.namespace, tile.workload)
        : null;
    nomadLink.dataset.href = nomadUrl ?? "";
    k8sLink.dataset.href = k8sUrl ?? "";
    nomadLink.classList.toggle("hidden", !nomadUrl);
    k8sLink.classList.toggle("hidden", !k8sUrl);

    seen.add(tile.key);
  }

  container.querySelectorAll(".card").forEach((card) => {
    if (!seen.has(card.getAttribute("data-service-name"))) card.remove();
  });

  filter();
}

function filter() {
  const query = document.getElementById("search").value.toLowerCase();
  document.querySelectorAll(".card").forEach((card) => {
    const match = card.getAttribute("data-name").toLowerCase().includes(query);
    card.classList.toggle("hidden", !match);
  });

  const clearBtn = document.getElementById("clear-search");
  if (clearBtn) {
    clearBtn.classList.toggle("hidden", query.length === 0);
  }
}

function clearSearch() {
  const searchInput = document.getElementById("search");
  searchInput.value = "";
  filter();
  searchInput.focus();
}

document.addEventListener("keydown", (e) => {
  const searchInput = document.getElementById("search");
  const isSearchFocused = document.activeElement === searchInput;
  const isServicesTabActive = !document
    .getElementById("tab-services")
    .classList.contains("hidden");

  if (e.key === "/" && !isSearchFocused && isServicesTabActive) {
    e.preventDefault();
    searchInput.focus();
    return;
  }

  if (e.key === "Escape" && isSearchFocused) {
    searchInput.blur();
    return;
  }

  if (e.key === "Enter" && isSearchFocused) {
    const visibleCards = Array.from(
      document.querySelectorAll(".card:not(.hidden)"),
    );
    if (visibleCards.length === 1) {
      e.preventDefault();
      window.open(visibleCards[0].href, "_blank");
    }
    return;
  }

  if (e.ctrlKey || e.metaKey || e.altKey) return;

  if (!isSearchFocused && ["h", "j", "k", "l"].includes(e.key)) {
    const visibleCards = Array.from(
      document.querySelectorAll(".card:not(.hidden)"),
    );
    if (visibleCards.length === 0) return;

    let currentIndex = visibleCards.indexOf(document.activeElement);
    e.preventDefault(); // Prevent scroll on j/k/Enter space

    if (currentIndex === -1) {
      currentIndex = 0;
    } else {
      let cols = 1;
      if (visibleCards.length > 1) {
        for (let i = 1; i < visibleCards.length; i++) {
          if (visibleCards[i].offsetTop === visibleCards[0].offsetTop) cols++;
          else break;
        }
      }

      if (e.key === "h") currentIndex--;
      else if (e.key === "l") currentIndex++;
      else if (e.key === "k") currentIndex -= cols;
      else if (e.key === "j") currentIndex += cols;

      if (currentIndex < 0) currentIndex = 0;
      if (currentIndex >= visibleCards.length)
        currentIndex = visibleCards.length - 1;
    }

    visibleCards[currentIndex].focus();
  }
});

document.getElementById("dashboard").addEventListener("click", (e) => {
  const link = e.target.closest(".nomad-link, .k8s-link");
  if (link?.dataset.href) {
    e.preventDefault();
    e.stopPropagation();
    window.open(link.dataset.href, "_blank");
  }
});

init();
