package main

import (
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A fake database: address -> record.
func fake(recs map[string]record) lookupFunc {
	return func(ip net.IP) (record, bool, error) {
		r, ok := recs[ip.String()]
		return r, ok, nil
	}
}

func rec(country string, lat, lng float64, acc uint16) record {
	var r record
	r.Country.ISOCode = country
	r.Location.Latitude, r.Location.Longitude, r.Location.AccuracyRadius = lat, lng, acc
	return r
}

func TestDecide(t *testing.T) {
	_, allowNet, _ := net.ParseCIDR("203.0.113.0/24")
	home := [2]float64{40.2, -74.6} // central New Jersey
	db := fake(map[string]record{
		"198.51.100.1": rec("US", 40.3, -74.5, 20),   // ~10 mi from home
		"198.51.100.2": rec("US", 30.33, -81.66, 50), // Jacksonville, ~790 mi
		"198.51.100.3": rec("US", 43.0, -81.0, 1000), // a coarse record ~590 mi out whose 1,000 km circle reaches into the radius
		"198.51.100.4": rec("DE", 52.5, 13.4, 100),
		"198.51.100.5": rec("US", 39.5, -76.0, 600), // ~85 mi, an accuracy circle that reaches back inside
		"203.0.113.9":  rec("CN", 31, 121, 20),      // allowlisted: never looked up
	})
	us := map[string]bool{"US": true}
	base := Config{Countries: us, AllowCIDRs: []*net.IPNet{allowNet}, DenyUnknown: true}
	withRadius := func(mode string) *Config {
		c := base
		c.RadiusMiles, c.RadiusMode, c.HasCenter, c.CenterLat, c.CenterLng = 100, mode, true, home[0], home[1]
		return &c
	}

	cases := []struct {
		name   string
		cfg    *Config
		ip     string
		allow  bool
		reason string
		would  bool
	}{
		{"us near home", &base, "198.51.100.1", true, "country_ok", false},
		{"us far, no radius", &base, "198.51.100.2", true, "country_ok", false},
		{"germany", &base, "198.51.100.4", false, "country", false},
		{"unknown address", &base, "198.51.100.99", false, "unknown", false},
		{"private", &base, "10.0.1.5", true, "private", false},
		{"loopback", &base, "127.0.0.1", true, "private", false},
		{"allowlisted skips the lookup", &base, "203.0.113.9", true, "allowlisted", false},
		{"report: far is let in and noted", withRadius("report"), "198.51.100.2", true, "radius_report", true},
		{"enforce: far is refused", withRadius("enforce"), "198.51.100.2", false, "radius", false},
		{"enforce: near is let in", withRadius("enforce"), "198.51.100.1", true, "country_ok", false},
		{"enforce: a coarse record whose circle reaches the radius is let in", withRadius("enforce"), "198.51.100.3", true, "country_ok", false},
		{"enforce: accuracy circle reaching inside the radius", withRadius("enforce"), "198.51.100.5", true, "country_ok", false},
		{"enforce: country still refused first", withRadius("enforce"), "198.51.100.4", false, "country", false},
		{"radius off", withRadius("off"), "198.51.100.2", true, "country_ok", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			d := decide(c.cfg, db, net.ParseIP(c.ip))
			if d.Allow != c.allow || d.Reason != c.reason || d.WouldBlock != c.would {
				t.Fatalf("got %+v, want allow=%t reason=%s would=%t", d, c.allow, c.reason, c.would)
			}
		})
	}

	t.Run("no centre means no radius even when asked for", func(t *testing.T) {
		c := withRadius("enforce")
		c.HasCenter = false
		if d := decide(c, db, net.ParseIP("198.51.100.2")); !d.Allow {
			t.Fatalf("refused with no centre: %+v", d)
		}
	})
	t.Run("unknown is let in when deny-unknown is off", func(t *testing.T) {
		c := base
		c.DenyUnknown = false
		if d := decide(&c, db, net.ParseIP("198.51.100.99")); !d.Allow || d.Reason != "unknown_allowed" {
			t.Fatalf("got %+v", d)
		}
	})
	t.Run("a lookup error is treated as unknown", func(t *testing.T) {
		bad := func(net.IP) (record, bool, error) { return record{}, false, os.ErrInvalid }
		if d := decide(&base, bad, net.ParseIP("198.51.100.1")); d.Allow {
			t.Fatalf("let in on a lookup error: %+v", d)
		}
	})
	t.Run("an empty country list lets every known country in", func(t *testing.T) {
		c := base
		c.Countries = map[string]bool{}
		if d := decide(&c, db, net.ParseIP("198.51.100.4")); !d.Allow {
			t.Fatalf("got %+v", d)
		}
	})
}

func TestMiles(t *testing.T) {
	// New York to Los Angeles is about 2,445 statute miles.
	if d := miles(40.7128, -74.0060, 34.0522, -118.2437); d < 2430 || d > 2460 {
		t.Fatalf("NY-LA = %.0f mi", d)
	}
	if d := miles(10, 10, 10, 10); d != 0 {
		t.Fatalf("same point = %f", d)
	}
}

func TestClientIP(t *testing.T) {
	cases := []struct{ header, want string }{
		{"", ""},
		{"203.0.113.7", "203.0.113.7"},
		// what a client sent first, and what the proxy appended last: the last one counts
		{"1.2.3.4, 203.0.113.7", "203.0.113.7"},
		{"1.2.3.4,203.0.113.7 ", "203.0.113.7"},
		{"not-an-address", ""},
		{"2001:db8::1", "2001:db8::1"},
	}
	for _, c := range cases {
		r := httptest.NewRequest("GET", "/check", nil)
		if c.header != "" {
			r.Header.Set("X-Forwarded-For", c.header)
		}
		got := ""
		if ip := clientIP(r); ip != nil {
			got = ip.String()
		}
		if got != c.want {
			t.Errorf("XFF %q: got %q, want %q", c.header, got, c.want)
		}
	}
}

func TestReadCenter(t *testing.T) {
	dir := t.TempDir()
	if _, _, ok, err := readCenter(filepath.Join(dir, "absent")); ok || err != nil {
		t.Fatalf("absent file: ok=%t err=%v", ok, err)
	}
	for body, wantErr := range map[string]bool{"40.2,-74.6\n": false, " 40.2 , -74.6 ": false, "40.2": true, "x,y": true, "95,0": true, "0,181": true} {
		p := filepath.Join(dir, "c")
		os.WriteFile(p, []byte(body), 0o644)
		_, _, ok, err := readCenter(p)
		if (err != nil) != wantErr || (err == nil && !ok) {
			t.Errorf("%q: ok=%t err=%v", body, ok, err)
		}
	}
}

// With no database loaded the service must refuse, not allow, and say it is not ready.
func TestNoDatabaseFailsClosed(t *testing.T) {
	s := &server{}
	s.m.decisions = map[string]uint64{}
	for path, h := range map[string]http.HandlerFunc{"/check": s.check, "/healthz": s.healthz} {
		w := httptest.NewRecorder()
		r := httptest.NewRequest("GET", path, nil)
		r.Header.Set("X-Forwarded-For", "198.51.100.1")
		h(w, r)
		if w.Code != http.StatusServiceUnavailable {
			t.Errorf("%s with no database: %d", path, w.Code)
		}
	}
}

// The real database, when one is at $GEOFENCE_TEST_DB (not in the repo; the test is skipped without it).
func TestRealDatabase(t *testing.T) {
	path := os.Getenv("GEOFENCE_TEST_DB")
	if path == "" {
		t.Skip("GEOFENCE_TEST_DB not set")
	}
	db, err := loadDatabase(path)
	if err != nil {
		t.Fatal(err)
	}
	s := &server{dbFile: path}
	s.m.decisions = map[string]uint64{}
	s.db.Store(db)
	s.cfg.Store(&Config{Countries: map[string]bool{"US": true}, DenyUnknown: true})
	for ip, want := range map[string]int{
		"8.8.8.8":           http.StatusOK,
		"1.1.1.1":           http.StatusForbidden, // not in the database at all
		"114.114.114.114":   http.StatusForbidden, // CN
		"10.0.1.5":          http.StatusOK,
		"1.2.3.4, 10.9.9.9": http.StatusOK,
	} {
		w := httptest.NewRecorder()
		r := httptest.NewRequest("GET", "/check", nil)
		r.Header.Set("X-Forwarded-For", ip)
		s.check(w, r)
		if w.Code != want {
			t.Errorf("%s: %d, want %d", ip, w.Code, want)
		}
	}
	w := httptest.NewRecorder()
	s.metrics(w, httptest.NewRequest("GET", "/metrics", nil))
	if !strings.Contains(w.Body.String(), `geofence_decisions_total{allow="true",reason="country_ok"}`) {
		t.Errorf("metrics lack the decision counter:\n%s", w.Body.String())
	}
}

// BenchmarkDecide is what one request costs the service uncached: a full database lookup and the
// decision. Run with the database: GEOFENCE_TEST_DB=... go test -run '^$' -bench Decide
func BenchmarkDecide(b *testing.B) {
	path := os.Getenv("GEOFENCE_TEST_DB")
	if path == "" {
		b.Skip("GEOFENCE_TEST_DB not set")
	}
	db, err := loadDatabase(path)
	if err != nil {
		b.Fatal(err)
	}
	cfg := &Config{Countries: map[string]bool{"US": true}, DenyUnknown: true, RadiusMiles: 100, RadiusMode: "enforce", HasCenter: true, CenterLat: 40.2, CenterLng: -74.6}
	ips := make([]net.IP, 4096)
	for i := range ips {
		ips[i] = net.IPv4(byte(1+i%222), byte(i>>3), byte(i*7), byte(i*13+1))
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		decide(cfg, db.lookup, ips[i%len(ips)])
	}
}

// The reader itself, against the real database when it is present (the fake lookups above never touch it).
func TestDatabaseLookup(t *testing.T) {
	path := os.Getenv("GEOFENCE_TEST_DB")
	if path == "" {
		path = "/clusterdata/geoip/GeoLite2-City.mmdb"
	}
	if _, err := os.Stat(path); err != nil {
		t.Skipf("no database at %s", path)
	}
	db, err := loadDatabase(path)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		name string
		ip   net.IP
		want string
	}{
		{"ipv4", net.ParseIP("8.8.8.8"), "US"},
		{"ipv4 as 4 bytes", net.ParseIP("8.8.8.8").To4(), "US"},
		{"ipv4-mapped", net.ParseIP("::ffff:8.8.8.8"), "US"},
		{"ipv6", net.ParseIP("2001:4860:4860::8888"), "US"},
		{"private", net.ParseIP("10.0.1.5"), ""},
	} {
		r, found, err := db.lookup(c.ip)
		if err != nil {
			t.Errorf("%s: %v", c.name, err)
		}
		if r.Country.ISOCode != c.want || found != (c.want != "") {
			t.Errorf("%s: got %q found=%v, want %q", c.name, r.Country.ISOCode, found, c.want)
		}
	}
	if _, _, err := db.lookup(net.IP{1, 2, 3}); err == nil {
		t.Error("malformed address: want an error")
	}
}
