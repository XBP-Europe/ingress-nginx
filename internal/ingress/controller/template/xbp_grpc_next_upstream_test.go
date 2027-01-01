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
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// balancer.lua adds a try on every attempt, so only grpc_next_upstream_tries and
// grpc_next_upstream_timeout end the retries of a GRPC request. The proxy_ directives
// do not apply to grpc_pass.
func TestTemplateGRPCNextUpstreamLimits(t *testing.T) {
	for _, tc := range []struct {
		protocol string
		want     int
	}{
		{"GRPC", 1},
		{"GRPCS", 1},
		{"HTTP", 0},
	} {
		t.Run(tc.protocol, func(t *testing.T) {
			dat := mustReadTemplateConfig(t)
			if len(dat.Servers) == 0 || len(dat.Servers[0].Locations) == 0 {
				t.Fatal("test/data/config.json must contain at least one server and one location")
			}

			loc := *dat.Servers[0].Locations[0]
			loc.Path = "/"
			loc.BackendProtocol = tc.protocol
			loc.Proxy.NextUpstreamTries = 7
			loc.Proxy.NextUpstreamTimeout = 11

			srv := *dat.Servers[0]
			srv.Hostname = "grpc.test"
			srv.Aliases = nil
			srv.Locations = []*ingress.Location{&loc}
			dat.Servers = []*ingress.Server{&srv}

			ngxTpl, err := NewTemplate(nginx.TemplatePath)
			if err != nil {
				t.Fatalf("invalid NGINX template: %v", err)
			}
			rt, err := ngxTpl.Write(&dat)
			if err != nil {
				t.Fatalf("invalid NGINX template: %v", err)
			}

			for _, directive := range []string{
				`grpc_next_upstream_tries\s+7;`,
				`grpc_next_upstream_timeout\s+11;`,
			} {
				if n := len(regexp.MustCompile(`\n\s*`+directive).FindAll(rt, -1)); n != tc.want {
					t.Errorf("%d directives match %q, want %d", n, directive, tc.want)
				}
			}
		})
	}
}
