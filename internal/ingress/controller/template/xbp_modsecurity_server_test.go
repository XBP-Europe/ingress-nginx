/*
Copyright 2026 The Kubernetes Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package template

import (
	"regexp"
	"strings"
	"testing"

	networking "k8s.io/api/networking/v1"

	"k8s.io/ingress-nginx/internal/ingress/annotations/authreq"
	"k8s.io/ingress-nginx/internal/ingress/annotations/mirror"
	"k8s.io/ingress-nginx/internal/ingress/annotations/modsecurity"
	"k8s.io/ingress-nginx/internal/ingress/controller/config"
	"k8s.io/ingress-nginx/internal/nginx"
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// xbp patch 0017: ModSecurity once per server.

const crsFile = "modsecurity_rules_file /etc/nginx/owasp-modsecurity-crs/nginx-modsecurity.conf;"

func wafLocation(path, snippet string) *ingress.Location {
	return &ingress.Location{
		Path: path,
		ModSecurity: modsecurity.Config{
			Enable: true, EnableSet: true, OWASPRules: true, Snippet: snippet,
		},
	}
}

func TestBuildModSecurityForServer(t *testing.T) {
	rules := "SecRuleEngine On\nSecRule ARGS \"@rx x\" \"id:1,phase:1,deny\""
	same := func() []*ingress.Location {
		return []*ingress.Location{wafLocation("/a/", rules), wafLocation("/a", rules), wafLocation("/", rules)}
	}
	plain := &ingress.Location{Path: "/plain"}
	off := &ingress.Location{Path: "/off", ModSecurity: modsecurity.Config{EnableSet: true}}
	withSnippet := func(l *ingress.Location, s string) *ingress.Location { l.ConfigurationSnippet = s; return l }

	testCases := []struct {
		description string
		cfg         config.Configuration
		server      *ingress.Server
		grouped     bool
	}{
		{"every location the same", config.Configuration{}, &ingress.Server{Locations: same()}, true},
		{"one location: nothing to share", config.Configuration{}, &ingress.Server{Locations: same()[:1]}, false},
		{"different snippets", config.Configuration{},
			&ingress.Server{Locations: []*ingress.Location{wafLocation("/a", rules), wafLocation("/b", rules+"\n")}}, false},
		{"one location without ModSecurity", config.Configuration{},
			&ingress.Server{Locations: append(same(), plain)}, false},
		{"no ModSecurity at all", config.Configuration{},
			&ingress.Server{Locations: []*ingress.Location{plain, {Path: "/x"}}}, false},
		{"modsecurity off everywhere (global ModSecurity)", config.Configuration{EnableModsecurity: true},
			&ingress.Server{Locations: []*ingress.Location{off, {Path: "/x", ModSecurity: modsecurity.Config{EnableSet: true}}}}, false},
		{"server-snippet defines a location", config.Configuration{},
			&ingress.Server{Locations: same(), ServerSnippet: "location /extra { return 200; }"}, false},
		{"server-snippet with modsecurity", config.Configuration{},
			&ingress.Server{Locations: same(), ServerSnippet: "modsecurity on;"}, false},
		{"server-snippet without either", config.Configuration{},
			&ingress.Server{Locations: same(), ServerSnippet: "add_header X-Test 1;"}, true},
		{"ConfigMap server-snippet defines a location", config.Configuration{ServerSnippet: "location /x {}"},
			&ingress.Server{Locations: same()}, false},
		{"configuration-snippet with modsecurity", config.Configuration{},
			&ingress.Server{Locations: append(same()[:2], withSnippet(wafLocation("/", rules), "modsecurity_rules 'x';"))}, false},
		{"configuration-snippet without modsecurity", config.Configuration{},
			&ingress.Server{Locations: append(same()[:2], withSnippet(wafLocation("/", rules), "proxy_buffering off;"))}, true},
		{"global ModSecurity, the same snippet everywhere", config.Configuration{EnableModsecurity: true},
			&ingress.Server{Locations: same()}, true},
	}
	for _, tc := range testCases {
		got := buildModSecurityForServer(tc.cfg, tc.server)
		want := ""
		if tc.grouped {
			want = buildModSecurityForLocation(tc.cfg, tc.server.Locations[0])
		}
		if got != want {
			t.Errorf("%v: got %q, want %q", tc.description, got, want)
		}
	}

	if got := buildModSecurityForServer("not a config", &ingress.Server{Locations: same()}); got != "" {
		t.Errorf("wrong config type: got %q", got)
	}
	if got := buildModSecurityForServer(config.Configuration{}, "not a server"); got != "" {
		t.Errorf("wrong server type: got %q", got)
	}
}

func TestBuildMirrorLocationsModSecurityOff(t *testing.T) {
	locs := []*ingress.Location{{Mirror: mirror.Config{Source: "/_mirror-a", Target: "http://m.example", Host: "m.example"}}}
	if got := buildMirrorLocations(locs); strings.Contains(got, "modsecurity") {
		t.Errorf("without the flag: %q", got)
	}
	if got := buildMirrorLocations(locs, false); strings.Contains(got, "modsecurity") {
		t.Errorf("flag false: %q", got)
	}
	if got := buildMirrorLocations(locs, true); !strings.Contains(got, "internal;\nmodsecurity off;\n") {
		t.Errorf("flag true: %q", got)
	}
}

// serverBlock returns the rendered server block of host.
func serverBlock(t *testing.T, conf, host string) string {
	t.Helper()
	start := strings.Index(conf, "## start server "+host+"\n")
	end := strings.Index(conf, "## end server "+host+"\n")
	if start < 0 || end < start {
		t.Fatalf("no server block for %v", host)
	}
	return conf[start:end]
}

// locationBlocks returns each location block of a server block (from its opening line to the next one).
func locationBlocks(server string) map[string]string {
	re := regexp.MustCompile(`(?m)^\s*location\s+(.*?)\s*\{\s*$`)
	idx := re.FindAllStringSubmatchIndex(server, -1)
	out := map[string]string{}
	for i, m := range idx {
		end := len(server)
		if i+1 < len(idx) {
			end = idx[i+1][0]
		}
		out[server[m[2]:m[3]]] = server[m[0]:end]
	}
	return out
}

func TestTemplateModSecurityOncePerServer(t *testing.T) {
	dat := mustReadTemplateConfig(t)
	if len(dat.Servers) < 2 || len(dat.Servers[1].Locations) == 0 {
		t.Fatalf("test/data/config.json must contain a server with a location")
	}
	base := *dat.Servers[1].Locations[0]
	prefix := networking.PathTypePrefix
	rules := "SecRuleEngine On\nSecRule REQUEST_FILENAME \"@streq /a/x\" \"id:10101,phase:1,pass,nolog\""
	loc := func(path, snippet string) *ingress.Location {
		l := base
		l.Path, l.PathType = path, &prefix
		l.ModSecurity = wafLocation(path, snippet).ModSecurity
		l.ExternalAuth = authreq.Config{}
		l.Mirror = mirror.Config{}
		l.CustomHTTPErrors = nil
		return &l
	}

	// waf.test: every location the same, plus an auth location, a mirror and the server's error pages
	authLoc := loc("/auth", rules)
	authLoc.ExternalAuth = authreq.Config{URL: "http://auth.example/check", Method: "GET"}
	mirrorLoc := loc("/m", rules)
	mirrorLoc.Mirror = mirror.Config{Source: "/_mirror-waf", Target: "http://m.example", Host: "m.example"}
	errLoc := loc("/", rules)
	errLoc.CustomHTTPErrors = []int{503}
	errLoc.DefaultBackendUpstreamName = "upstream-default-backend"
	waf := *dat.Servers[1]
	waf.Hostname, waf.Aliases, waf.ServerSnippet = "waf.test", nil, ""
	waf.Locations = []*ingress.Location{loc("/a/", rules), loc("/a", rules), authLoc, mirrorLoc, errLoc}

	// mixed.test: the snippets differ, so ModSecurity stays per location
	mixed := *dat.Servers[1]
	mixed.Hostname, mixed.Aliases, mixed.ServerSnippet = "mixed.test", nil, ""
	mixed.Locations = []*ingress.Location{loc("/a", rules), loc("/b", rules+"\nSecRule ARGS \"@rx y\" \"id:10102,phase:1,pass,nolog\"")}

	dat.Servers = append(dat.Servers, &waf, &mixed)
	dat.Cfg.CustomHTTPErrors = []int{418} // the ConfigMap's error pages, in every server
	ngxTpl, err := NewTemplate(nginx.TemplatePath)
	if err != nil {
		t.Fatalf("invalid NGINX template: %v", err)
	}
	rt, err := ngxTpl.Write(&dat)
	if err != nil {
		t.Fatalf("invalid NGINX template: %v", err)
	}
	conf := string(rt)
	if !strings.Contains(conf, "load_module /etc/nginx/modules/ngx_http_modsecurity_module.so;") {
		t.Error("the ModSecurity module is not loaded")
	}

	s := serverBlock(t, conf, "waf.test")
	if n := strings.Count(s, crsFile); n != 1 {
		t.Errorf("waf.test: %d CRS files, want 1", n)
	}
	if n := strings.Count(s, "modsecurity_rules '"); n != 1 {
		t.Errorf("waf.test: %d modsecurity_rules blocks, want 1", n)
	}
	firstLoc := regexp.MustCompile(`(?m)^\s*location\s`).FindStringIndex(s)
	if firstLoc == nil || strings.Index(s, crsFile) > firstLoc[0] || strings.Index(s, "modsecurity on;") > firstLoc[0] {
		t.Errorf("waf.test: the ModSecurity directives must come before the first location:\n%s", s)
	}
	locs := locationBlocks(s)
	for path, block := range locs {
		isInternal := strings.Contains(block, "internal;")
		switch {
		case isInternal && !strings.Contains(block, "modsecurity off;"):
			t.Errorf("waf.test: internal location %v without modsecurity off:\n%s", path, block)
		case !isInternal && strings.Contains(block, "modsecurity"):
			t.Errorf("waf.test: location %v has its own ModSecurity directives:\n%s", path, block)
		}
	}
	for _, want := range []string{`= /_external-auth-`, `= "/_mirror-waf"`, `@custom_upstream-default-backend_503`,
		`@custom_upstream-default-backend_418`} {
		found := false
		for path := range locs {
			if strings.HasPrefix(path, want) {
				found = true
			}
		}
		if !found {
			t.Errorf("waf.test: no location %v… (test setup)", want)
		}
	}

	// The ConfigMap's error pages come after the server's own block (serverBlock ends at "## end server").
	if !regexp.MustCompile(`(?s)location @custom_upstream-default-backend_418 \{\s*internal;\s*#[^\n]*\n\s*modsecurity off;`).MatchString(s) {
		t.Errorf("waf.test: the ConfigMap error page location lacks modsecurity off:\n%s", s)
	}

	m := serverBlock(t, conf, "mixed.test")
	if n := strings.Count(m, crsFile); n != 2 {
		t.Errorf("mixed.test: %d CRS files, want 2 (per location)", n)
	}
	if strings.Contains(m, "xbp controller patch 0017") {
		t.Error("mixed.test: grouped although the snippets differ")
	}
}
