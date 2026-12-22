// geofence is the public edge's geo filter (K3S_MIGRATION.md, Phase 4.5, item E5): a tiny HTTP
// service that Traefik's forwardAuth middleware asks "may this client in?" before it routes a
// request. 200 means yes, 403 means no, and anything else (the service down, a 5xx) makes
// Traefik refuse the request, so the filter fails closed.
//
// It decides from a MaxMind City database read off a directory (the NFS share):
//
//  1. an address in -allow-cidr is let in, without a lookup;
//  2. a private or loopback address is let in (the LAN and the router's hairpin);
//  3. an address the database does not know is refused (-deny-unknown);
//  4. a country outside -countries is refused;
//  5. the radius: if a centre is configured, an address that is DEFINITELY outside it is
//     refused (enforce) or logged as "would-block" and let in (report). "Definitely" means the
//     database's own accuracy circle lies entirely outside the radius, so a coarse record whose
//     circle reaches into the radius is let in, and only one that cannot be inside it is refused.
//
// The database is read into memory, not mapped, so replacing the file on the share (or having it
// replaced half-written) can never fault the process; the file's mtime is polled and a changed
// file is swapped in atomically, with the old one kept if the new one does not open.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"math"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/oschwald/maxminddb-golang/v2"
)

const (
	kmPerMile     = 1.609344
	earthRadiusMi = 3958.8
)

// record is the part of a City record the filter uses.
type record struct {
	Country struct {
		ISOCode string `maxminddb:"iso_code"`
	} `maxminddb:"country"`
	Location struct {
		Latitude       float64 `maxminddb:"latitude"`
		Longitude      float64 `maxminddb:"longitude"`
		AccuracyRadius uint16  `maxminddb:"accuracy_radius"` // km
	} `maxminddb:"location"`
}

type lookupFunc func(ip net.IP) (rec record, found bool, err error)

// Config is what the decision depends on.
type Config struct {
	Countries   map[string]bool
	AllowCIDRs  []*net.IPNet
	DenyUnknown bool
	// Radius: only when RadiusMiles > 0 and a centre is set. Mode is "off", "report" or "enforce".
	RadiusMiles float64
	RadiusMode  string
	HasCenter   bool
	CenterLat   float64
	CenterLng   float64
}

func (c *Config) radiusActive() bool {
	return c.HasCenter && c.RadiusMiles > 0 && c.RadiusMode != "off"
}

// Decision is the outcome for one address.
type Decision struct {
	Allow  bool
	Reason string // short, stable: used as a metric label
	Detail string // free text for the log
	// WouldBlock: allowed only because the radius is in report mode.
	WouldBlock bool
}

func miles(lat1, lng1, lat2, lng2 float64) float64 {
	r := math.Pi / 180
	dLat, dLng := (lat2-lat1)*r, (lng2-lng1)*r
	a := math.Sin(dLat/2)*math.Sin(dLat/2) + math.Cos(lat1*r)*math.Cos(lat2*r)*math.Sin(dLng/2)*math.Sin(dLng/2)
	return earthRadiusMi * 2 * math.Asin(math.Min(1, math.Sqrt(a)))
}

func decide(cfg *Config, lookup lookupFunc, ip net.IP) Decision {
	for _, n := range cfg.AllowCIDRs {
		if n.Contains(ip) {
			return Decision{Allow: true, Reason: "allowlisted"}
		}
	}
	if ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
		return Decision{Allow: true, Reason: "private"}
	}
	rec, found, err := lookup(ip)
	if err != nil || !found || rec.Country.ISOCode == "" {
		if cfg.DenyUnknown {
			return Decision{Reason: "unknown"}
		}
		return Decision{Allow: true, Reason: "unknown_allowed"}
	}
	if len(cfg.Countries) > 0 && !cfg.Countries[rec.Country.ISOCode] {
		return Decision{Reason: "country", Detail: rec.Country.ISOCode}
	}
	if cfg.radiusActive() {
		d := miles(cfg.CenterLat, cfg.CenterLng, rec.Location.Latitude, rec.Location.Longitude)
		slack := float64(rec.Location.AccuracyRadius) / kmPerMile
		// Refuse only when the whole accuracy circle is outside the radius.
		if d-slack > cfg.RadiusMiles {
			detail := fmt.Sprintf("%s %.0f mi from the centre (accuracy %d km)", rec.Country.ISOCode, d, rec.Location.AccuracyRadius)
			if cfg.RadiusMode == "enforce" {
				return Decision{Reason: "radius", Detail: detail}
			}
			return Decision{Allow: true, Reason: "radius_report", Detail: detail, WouldBlock: true}
		}
	}
	return Decision{Allow: true, Reason: "country_ok", Detail: rec.Country.ISOCode}
}

// clientIP picks the address to judge from X-Forwarded-For. forwardAuth is configured with
// trustForwardHeader=false, so Traefik writes the real connection address there itself, and the
// edge's entrypoint trusts no proxies. Even so, the LAST entry is the one a proxy appended;
// anything a client sent comes before it.
func clientIP(r *http.Request) net.IP {
	v := r.Header.Get("X-Forwarded-For")
	if v == "" {
		return nil
	}
	parts := strings.Split(v, ",")
	return net.ParseIP(strings.TrimSpace(parts[len(parts)-1]))
}

// database is a loaded City database and where it came from.
type database struct {
	reader *maxminddb.Reader
	mtime  time.Time
	size   int64
	built  time.Time
}

func (d *database) lookup(ip net.IP) (record, bool, error) {
	var rec record
	addr, ok := netip.AddrFromSlice(ip)
	if !ok {
		return rec, false, fmt.Errorf("invalid address %q", ip)
	}
	// Unmap: a 4-in-6 address (net.ParseIP returns 16 bytes) must be looked up as the IPv4 it is.
	err := d.reader.Lookup(addr.Unmap()).Decode(&rec)
	return rec, rec.Country.ISOCode != "", err
}

func loadDatabase(path string) (*database, error) {
	st, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	r, err := maxminddb.OpenBytes(raw)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if !strings.Contains(r.Metadata.DatabaseType, "City") {
		return nil, fmt.Errorf("%s: database type %q is not a City database", path, r.Metadata.DatabaseType)
	}
	return &database{reader: r, mtime: st.ModTime(), size: st.Size(), built: time.Unix(int64(r.Metadata.BuildEpoch), 0)}, nil
}

// readCenter parses "lat,lng" from a file. A missing file is not an error: no centre, no radius.
func readCenter(path string) (lat, lng float64, ok bool, err error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return 0, 0, false, nil
	}
	if err != nil {
		return 0, 0, false, err
	}
	f := strings.Split(strings.TrimSpace(string(b)), ",")
	if len(f) != 2 {
		return 0, 0, false, fmt.Errorf("%s: want \"lat,lng\"", path)
	}
	if lat, err = strconv.ParseFloat(strings.TrimSpace(f[0]), 64); err != nil {
		return 0, 0, false, fmt.Errorf("%s: %w", path, err)
	}
	if lng, err = strconv.ParseFloat(strings.TrimSpace(f[1]), 64); err != nil {
		return 0, 0, false, fmt.Errorf("%s: %w", path, err)
	}
	if lat < -90 || lat > 90 || lng < -180 || lng > 180 {
		return 0, 0, false, fmt.Errorf("%s: out of range", path)
	}
	return lat, lng, true, nil
}

// counters are the metrics, kept as plain atomics and written in the Prometheus text format, so
// the image has no dependency beyond the database reader.
type counters struct {
	mu        sync.Mutex
	decisions map[string]uint64 // "allow|reason" -> count
	badReq    atomic.Uint64
	reloadOK  atomic.Uint64
	reloadErr atomic.Uint64
}

func (c *counters) count(allow bool, reason string) {
	k := fmt.Sprintf("%t|%s", allow, reason)
	c.mu.Lock()
	c.decisions[k]++
	c.mu.Unlock()
}

type server struct {
	cfg      atomic.Pointer[Config]
	db       atomic.Pointer[database]
	m        counters
	dbFile   string
	logAllow bool
}

func (s *server) check(w http.ResponseWriter, r *http.Request) {
	db := s.db.Load()
	cfg := s.cfg.Load()
	if db == nil || cfg == nil {
		http.Error(w, "no database", http.StatusServiceUnavailable)
		return
	}
	ip := clientIP(r)
	if ip == nil {
		s.m.badReq.Add(1)
		s.logLine("block", "no_address", "", "", r)
		http.Error(w, "no client address", http.StatusForbidden)
		return
	}
	d := decide(cfg, db.lookup, ip)
	s.m.count(d.Allow, d.Reason)
	switch {
	case !d.Allow:
		s.logLine("block", d.Reason, d.Detail, ip.String(), r)
		http.Error(w, "forbidden", http.StatusForbidden)
	case d.WouldBlock:
		s.logLine("would-block", d.Reason, d.Detail, ip.String(), r)
		w.WriteHeader(http.StatusOK)
	default:
		if s.logAllow {
			s.logLine("allow", d.Reason, d.Detail, ip.String(), r)
		}
		w.WriteHeader(http.StatusOK)
	}
}

func (s *server) logLine(decision, reason, detail, ip string, r *http.Request) {
	line, _ := json.Marshal(map[string]string{
		"decision": decision, "reason": reason, "detail": detail, "ip": ip,
		// Traefik sends the original host in X-Forwarded-Host.
		"host": r.Header.Get("X-Forwarded-Host"),
	})
	fmt.Fprintln(os.Stdout, string(line))
}

func (s *server) healthz(w http.ResponseWriter, _ *http.Request) {
	if s.db.Load() == nil {
		http.Error(w, "no database", http.StatusServiceUnavailable)
		return
	}
	fmt.Fprintln(w, "ok")
}

func (s *server) metrics(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	fmt.Fprintln(w, "# HELP geofence_decisions_total Requests answered, by outcome and reason.")
	fmt.Fprintln(w, "# TYPE geofence_decisions_total counter")
	s.m.mu.Lock()
	ks := make([]string, 0, len(s.m.decisions))
	for k := range s.m.decisions {
		ks = append(ks, k)
	}
	sort.Strings(ks)
	for _, k := range ks {
		a, reason, _ := strings.Cut(k, "|")
		fmt.Fprintf(w, "geofence_decisions_total{allow=%q,reason=%q} %d\n", a, reason, s.m.decisions[k])
	}
	s.m.mu.Unlock()
	fmt.Fprintf(w, "# TYPE geofence_bad_requests_total counter\ngeofence_bad_requests_total %d\n", s.m.badReq.Load())
	fmt.Fprintf(w, "# TYPE geofence_database_reloads_total counter\ngeofence_database_reloads_total{result=\"ok\"} %d\ngeofence_database_reloads_total{result=\"error\"} %d\n", s.m.reloadOK.Load(), s.m.reloadErr.Load())
	if db := s.db.Load(); db != nil {
		fmt.Fprintf(w, "# HELP geofence_database_build_timestamp_seconds When MaxMind built the loaded database.\n# TYPE geofence_database_build_timestamp_seconds gauge\ngeofence_database_build_timestamp_seconds %d\n", db.built.Unix())
		fmt.Fprintf(w, "# TYPE geofence_database_loaded gauge\ngeofence_database_loaded 1\n")
	} else {
		fmt.Fprintf(w, "# TYPE geofence_database_loaded gauge\ngeofence_database_loaded 0\n")
	}
	if c := s.cfg.Load(); c != nil {
		on := 0
		if c.radiusActive() {
			on = 1
		}
		fmt.Fprintf(w, "# HELP geofence_radius_active 1 when a radius is configured and a centre file was read.\n# TYPE geofence_radius_active gauge\ngeofence_radius_active %d\n", on)
	}
}

// reload (re)reads the centre and, when the file changed, the database. Errors keep what is
// loaded; the first load failing leaves the service not ready.
func (s *server) reload(base Config, centerFile string) {
	cfg := base
	lat, lng, ok, err := readCenter(centerFile)
	if err != nil {
		log.Printf("centre: %v (radius disabled)", err)
	}
	cfg.HasCenter, cfg.CenterLat, cfg.CenterLng = ok, lat, lng
	if old := s.cfg.Load(); old == nil || old.HasCenter != cfg.HasCenter || old.CenterLat != cfg.CenterLat || old.CenterLng != cfg.CenterLng {
		log.Printf("config: countries=%v radius=%.0f mi mode=%s centre-set=%t", sortedKeys(cfg.Countries), cfg.RadiusMiles, cfg.RadiusMode, cfg.HasCenter)
	}
	s.cfg.Store(&cfg)

	st, err := os.Stat(s.dbFile)
	if err != nil {
		s.m.reloadErr.Add(1)
		log.Printf("database: %v", err)
		return
	}
	if cur := s.db.Load(); cur != nil && cur.mtime.Equal(st.ModTime()) && cur.size == st.Size() {
		return
	}
	db, err := loadDatabase(s.dbFile)
	if err != nil {
		s.m.reloadErr.Add(1)
		log.Printf("database: not replaced: %v", err)
		return
	}
	s.db.Store(db)
	s.m.reloadOK.Add(1)
	log.Printf("database: loaded %s (%s, built %s, %d MB)", s.dbFile, db.reader.Metadata.DatabaseType, db.built.UTC().Format("2006-01-02"), db.size>>20)
}

func sortedKeys(m map[string]bool) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func main() {
	var (
		dir         = flag.String("dir", "/data", "directory holding the database and the optional `center` file")
		dbName      = flag.String("db", "GeoLite2-City.mmdb", "database file name inside -dir")
		listen      = flag.String("listen", ":8080", "listen address")
		countries   = flag.String("countries", "US", "comma-separated ISO country codes let in (empty: any)")
		allowCIDRs  = flag.String("allow-cidr", "", "comma-separated CIDRs let in without a lookup")
		denyUnknown = flag.Bool("deny-unknown", true, "refuse addresses the database does not know")
		radius      = flag.Float64("radius-miles", 0, "radius around the centre file's point; 0 disables")
		radiusMode  = flag.String("radius-mode", "report", "off, report or enforce")
		poll        = flag.Duration("poll", time.Minute, "how often to look for a changed database and centre file")
		logAllow    = flag.Bool("log-allowed", false, "also log allowed requests")
	)
	flag.Parse()

	switch *radiusMode {
	case "off", "report", "enforce":
	default:
		log.Fatalf("-radius-mode must be off, report or enforce, not %q", *radiusMode)
	}
	base := Config{Countries: map[string]bool{}, DenyUnknown: *denyUnknown, RadiusMiles: *radius, RadiusMode: *radiusMode}
	for _, c := range strings.Split(*countries, ",") {
		if c = strings.ToUpper(strings.TrimSpace(c)); c != "" {
			base.Countries[c] = true
		}
	}
	for _, c := range strings.Split(*allowCIDRs, ",") {
		if c = strings.TrimSpace(c); c == "" {
			continue
		}
		_, n, err := net.ParseCIDR(c)
		if err != nil {
			log.Fatalf("-allow-cidr %q: %v", c, err)
		}
		base.AllowCIDRs = append(base.AllowCIDRs, n)
	}

	s := &server{dbFile: filepath.Join(*dir, *dbName), logAllow: *logAllow}
	s.m.decisions = map[string]uint64{}
	centerFile := filepath.Join(*dir, "center")
	s.reload(base, centerFile)

	mux := http.NewServeMux()
	mux.HandleFunc("/check", s.check)
	mux.HandleFunc("/healthz", s.healthz)
	mux.HandleFunc("/metrics", s.metrics)
	srv := &http.Server{Addr: *listen, Handler: mux, ReadHeaderTimeout: 5 * time.Second, WriteTimeout: 10 * time.Second}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	go func() {
		t := time.NewTicker(*poll)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				s.reload(base, centerFile)
			}
		}
	}()
	go func() {
		<-ctx.Done()
		sh, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		srv.Shutdown(sh)
	}()
	log.Printf("listening on %s", *listen)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}
