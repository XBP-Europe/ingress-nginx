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
	"testing"

	"k8s.io/ingress-nginx/internal/nginx"
)

// xbp patch 0012: the upstream_balancer block states its keepalive either way, since
// nginx >= 1.29.7 keeps 32 connections per upstream when the directive is missing; and
// its cache is per location ("local"), so a location using HTTP/2 to a backend
// (proxy-http-version "2") and one using HTTP/1.1 never share a connection.
func TestUpstreamBalancerKeepalive(t *testing.T) {
	block := regexp.MustCompile(`(?s)upstream upstream_balancer \{.*?\n\s*\}`)
	for _, tc := range []struct {
		connections int
		want        string
	}{
		{320, "keepalive 320 local;"},
		{0, "keepalive 0;"},
	} {
		dat := mustReadTemplateConfig(t)
		dat.Cfg.UpstreamKeepaliveConnections = tc.connections
		ngxTpl, err := NewTemplate(nginx.TemplatePath)
		if err != nil {
			t.Fatalf("invalid NGINX template: %v", err)
		}
		rt, err := ngxTpl.Write(&dat)
		if err != nil {
			t.Fatalf("invalid NGINX template: %v", err)
		}
		// The http block's upstream_balancer comes first (the stream one has no keepalive).
		b := block.Find(rt)
		if b == nil {
			t.Fatal("no upstream_balancer block in the rendered configuration")
		}
		if n := regexp.MustCompile(`\n\s*keepalive `).FindAll(b, -1); len(n) != 1 {
			t.Errorf("connections %d: %d keepalive directives in upstream_balancer, want 1:\n%s", tc.connections, len(n), b)
		}
		if !regexp.MustCompile(regexp.QuoteMeta(tc.want)).Match(b) {
			t.Errorf("connections %d: upstream_balancer lacks %q:\n%s", tc.connections, tc.want, b)
		}
	}
}
