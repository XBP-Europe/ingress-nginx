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

	apiv1 "k8s.io/api/core/v1"
	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/tools/record"

	"k8s.io/ingress-nginx/internal/ingress/annotations"
	"k8s.io/ingress-nginx/internal/ingress/annotations/authreq"
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// xbp patch 0006

const culpritConfig = `main_level_line;
http {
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
	## start auth upstream a.example.com
	upstream auth-a {
		server auth.invalid:80;
	}
	## end auth upstream a.example.com
	proxy_after_auth_line;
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

stream {
	stream_level_line;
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
		{"upstream of an auth-url", "server auth.invalid:80;", 1, "a.example.com", "", ""},
		{"http level behind it", "proxy_after_auth_line", 1, "", "", ""},
		{"stream", "stream_level_line", 1, "", "", ""},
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

// configMapStore has the controller's ConfigMap, or none.
type configMapStore struct {
	fakeIngressStore
	configMap *apiv1.ConfigMap
}

func (s *configMapStore) GetConfigMap(key string) (*apiv1.ConfigMap, error) {
	if s.configMap == nil || key != "ingress-nginx/controller" {
		return nil, fmt.Errorf("no object matching key %q in local store", key)
	}
	return s.configMap, nil
}

// xbp patch 0023: who gets the event, and what it says.
func TestReportRejection(t *testing.T) {
	const file = "/tmp/nginx/nginx-cfg42"
	at := func(needle string) string {
		return fmt.Sprintf("2026/09/28 20:00:00 [emerg] 42#42: \"x\" directive is duplicate in %v:%v\n", file, lineOf(t, needle, 1))
	}
	lines := strings.Split(culpritConfig, "\n")
	httpEnd := 0
	for i, l := range lines {
		if l == "}" {
			httpEnd = i + 1
			break
		}
	}
	ing := func(name, host, authURL string) *ingress.Ingress {
		return &ingress.Ingress{
			Ingress: networking.Ingress{
				TypeMeta:   metav1.TypeMeta{Kind: "Ingress"},
				ObjectMeta: metav1.ObjectMeta{Namespace: "ns1", Name: name},
				Spec:       networking.IngressSpec{Rules: []networking.IngressRule{{Host: host}}},
			},
			ParsedAnnotations: &annotations.Ingress{ExternalAuth: authreq.Config{URL: authURL}},
		}
	}
	for _, tc := range []struct {
		name, out string
		noMap     bool
		want      []string // parts of the event; none: no event
		object    string   // kind and name of what gets it
	}{
		{"http block", at("proxy_http_level_line"), false, []string{`"x" directive is duplicate`, "the http-snippet of this ConfigMap"}, "ConfigMap controller"},
		{
			"end of the http block", fmt.Sprintf("[emerg] \"proxy_busy_buffers_size\" must be less than x in %v:%v\n", file, httpEnd), false,
			[]string{"at the end of the http block", "or an annotation or snippet of an Ingress"}, "ConfigMap controller",
		},
		{"stream block", at("stream_level_line"), false, []string{"the stream-snippet of this ConfigMap or of an Ingress"}, "ConfigMap controller"},
		{"main block", at("main_level_line"), false, []string{"outside the http and stream blocks: a setting or the main-snippet of this ConfigMap"}, "ConfigMap controller"},
		{
			"braces", fmt.Sprintf("nginx: [emerg] unexpected end of file, expecting \"}\" in %v:%v\n", file, len(lines)), false,
			[]string{"a brace too many or too few in a snippet, of this ConfigMap or of an Ingress"}, "ConfigMap controller",
		},
		{
			"no place", "nginx: [emerg] could not build map_hash, you should increase map_hash_bucket_size: 64\nnginx: test failed\n", false,
			[]string{"could not build map_hash, you should increase map_hash_bucket_size: 64. NGINX names no line of nginx.conf: a setting or snippet of this ConfigMap, or an annotation of an Ingress"}, "ConfigMap controller",
		},
		{
			"an included file", "[emerg] unknown directive \"y\" in /etc/nginx/custom/a.conf:3\n", false,
			[]string{`unknown directive "y" in /etc/nginx/custom/a.conf:3`}, "ConfigMap controller",
		},
		{"no ConfigMap", at("proxy_http_level_line"), true, nil, ""},
		{"no [emerg]", "nginx: some warning\n", false, nil, ""},
		{"auth-url: only the Ingress that has one", at("server auth.invalid:80;"), false, []string{"the upstream of an auth-url of host a.example.com"}, "Ingress with-auth"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rec := record.NewFakeRecorder(10)
			rec.IncludeObject = true
			s := &configMapStore{configMap: &apiv1.ConfigMap{
				TypeMeta: metav1.TypeMeta{Kind: "ConfigMap"}, ObjectMeta: metav1.ObjectMeta{Namespace: "ingress-nginx", Name: "controller"},
			}}
			s.ingresses = []*ingress.Ingress{ing("plain", "a.example.com", ""), ing("with-auth", "a.example.com", "http://auth.invalid"), ing("other", "b.example.com", "http://auth.invalid")}
			if tc.noMap {
				s.configMap = nil
			}
			n := &NGINXController{store: s, recorder: rec, cfg: &Configuration{ConfigMapName: "ingress-nginx/controller"}}
			n.reportRejection([]byte(culpritConfig), tc.out, file)
			close(rec.Events)
			var got []string
			for e := range rec.Events {
				got = append(got, e)
			}
			t.Log(got)
			if len(tc.want) == 0 {
				if len(got) != 0 {
					t.Errorf("events %q, want none", got)
				}
				return
			}
			if len(got) == 1 && tc.object == "Ingress with-auth" != strings.Contains(got[0], "kind=Ingress") {
				t.Errorf("event %q, want it on %v", got[0], tc.object)
			}
			if len(got) != 1 || !strings.HasPrefix(got[0], "Warning ConfigurationRejected NGINX rejected the configuration") {
				t.Fatalf("events %q, want one", got)
			}
			for _, w := range tc.want {
				if !strings.Contains(got[0], w) {
					t.Errorf("event %q, want %q in it", got[0], w)
				}
			}
		})
	}
}
