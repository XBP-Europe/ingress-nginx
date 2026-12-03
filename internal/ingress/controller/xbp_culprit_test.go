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

package controller

import (
	"fmt"
	"strings"
	"testing"
)

// xbp patch 0006

const culpritConfig = `http {
	## start server a.example.com
	server {
		server_name a.example.com ;
		more_set_headers "X-Server-Snippet: 1";
		location = /_external-auth-Lw-Prefix {
			internal;
			auth_snippet_line;
		}
		location / {
			set $namespace      "ns1";
			set $ingress_name   "app";
			set $service_name   "svc";
			proxy_redirect off;
			proxy_redirect off;
		}
		location ~* "^/zzbad(" {
			set $namespace      "ns1";
			set $ingress_name   "regex";
			set $service_name   "svc";
		}
		location ~* "^/_auth-bad(" {
			internal;
		}
	}
	## end server a.example.com
	proxy_http_level_line;
	## start server _
	server {
		location / {
			set $namespace      "ns2";
			set $ingress_name   "catch-all";
			bad_directive;
		}
	}
	## end server _
}
`

func lineOf(t *testing.T, needle string, nth int) int {
	t.Helper()
	seen := 0
	for i, l := range strings.Split(culpritConfig, "\n") {
		if strings.Contains(l, needle) {
			seen++
			if seen == nth {
				return i + 1
			}
		}
	}
	t.Fatalf("%q not found", needle)
	return 0
}

func TestLocateRejection(t *testing.T) {
	const file = "/tmp/nginx/nginx-cfg42"
	out := func(line int) string {
		return fmt.Sprintf("2026/09/28 20:00:00 [emerg] 42#42: \"x\" directive is duplicate in %v:%v\nnginx: configuration file %v test failed\n", file, line, file)
	}
	cases := []struct {
		name, needle         string
		nth                  int
		host, namespace, ing string
	}{
		{"configuration-snippet in an Ingress location", "proxy_redirect off;", 2, "a.example.com", "ns1", "app"},
		{"server-snippet", "X-Server-Snippet", 1, "a.example.com", "", ""},
		{"auxiliary auth location", "auth_snippet_line", 1, "a.example.com", "", ""},
		{"http level", "proxy_http_level_line", 1, "", "", ""},
		{"catch-all server", "bad_directive", 1, "_", "ns2", "catch-all"},
		// 0015: nginx names the location line itself for an invalid regex path
		{"regex path: the location line", `location ~* "^/zzbad("`, 1, "a.example.com", "ns1", "regex"},
		{"auxiliary location line: host level", `location ~* "^/_auth-bad("`, 1, "a.example.com", "", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			line := lineOf(t, c.needle, c.nth)
			r, ok := locateRejection([]byte(culpritConfig), out(line), file)
			if !ok {
				t.Fatal("not located")
			}
			if r.line != line || r.host != c.host || r.namespace != c.namespace || r.name != c.ing {
				t.Errorf("got line %v host %q ingress %q/%q, want %v %q %q/%q", r.line, r.host, r.namespace, r.name, line, c.host, c.namespace, c.ing)
			}
			if r.message != `"x" directive is duplicate` {
				t.Errorf("message %q", r.message)
			}
		})
	}
}

func TestLocateRejectionOtherFile(t *testing.T) {
	out := "[emerg] 1#1: unknown directive \"x\" in /etc/nginx/modsecurity/modsecurity.conf:3\n"
	if _, ok := locateRejection([]byte(culpritConfig), out, "/tmp/nginx/nginx-cfg42"); ok {
		t.Error("an error in another file must not be located in nginx.conf")
	}
	if _, ok := locateRejection([]byte(culpritConfig), "no emerg line at all", "/tmp/nginx/nginx-cfg42"); ok {
		t.Error("output without [emerg] must not be located")
	}
}
