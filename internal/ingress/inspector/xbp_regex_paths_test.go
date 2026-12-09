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

package inspector

import (
	"strings"
	"testing"

	networking "k8s.io/api/networking/v1"
)

// xbp patch 0016. nginx's verdict on each path as `location ~* "^<path>"` in our image
// (nginx 1.31.10, PCRE; `nginx -t`, 2026-11-26 and 2026-12-09): the check must never refuse what nginx accepts,
// except a named capture group, which nginx accepts but makes a variable of every server.
var regexPathCases = []struct {
	path        string
	nginxAccept bool
	refused     bool // by ValidateRegexPaths
}{
	{`/zzbad(`, false, true},  // missing )
	{`/a)`, false, true},      // unmatched parentheses
	{`/[a`, false, true},      // missing terminating ]
	{`/a\`, false, true},      // \ at end of pattern
	{`/a|*b`, false, true},    // nothing to repeat
	{`/[z-a]`, false, true},   // range out of order
	{`/(*foo)`, false, true},  // (*VERB) not recognized
	{`/[a-\d]`, false, false}, // RE2: "invalid escape sequence", as for \h (valid PCRE): left to nginx
	{`/(?!x)(`, false, false}, // RE2 stops at the look-ahead: left to nginx, as before
	{`/a**`, false, false},    // RE2: nested repetition, also valid possessive syntax: left to nginx
	{`/api/(v1|v2)/.*`, true, false},
	{`/(?!internal).*`, true, false},
	{`/(?<=a)b`, true, false},
	{`/(a)\1`, true, false},
	{`/a*+`, true, false},
	{`/\h`, true, false},
	{`/a{2000}`, true, false},
	{`/a{,3}`, true, false},
	{`/foo(/|$)(.*)`, true, false},
	{`/api/v1/(orders)(/.*|$)`, true, false},
	{`/(.*|$)`, true, false},      // a production catch-all path
	{`/(favicon.*)`, true, false}, // a production path
	{`/(static/.*)`, true, false}, // a production path
	{`/[]a]`, true, false},
	{`/\Qa(b\E`, true, false},
	{`/(?<name>x)`, true, true},                     // named groups: a variable of every server
	{`/(?P<name>x)`, true, true},                    // the same
	{`/(?'name'x)`, true, true},                     // the same
	{`/a/(?<http_authorization>[^/]*)`, true, true}, // $http_authorization empty for every other host
	{`/a/(?<host>[^/]*)`, false, true},              // nginx: the duplicate "host" variable
	{`/a/(?<request_uri>x)`, false, true},           // nginx: the duplicate "request_uri" variable
	{`/a/(?<x>a)/(?<x>b)`, false, true},             // two named subpatterns have the same name
	{`/(?<!a)b`, true, false},                       // a look-behind is no named group
	{`/\(?<x>`, true, false},                        // an escaped parenthesis: no group
	{`/[(?<x>]`, true, false},                       // in a character class: no group
	{`/[]a(?<x>]`, true, false},                     // ] first in the class is a literal
	{`/\Q(?<x>\E`, true, false},                     // quoted: no group
	{`/(?|(a)|(b))`, true, false},                   // a branch reset is fine
	{`/plain/path_1.2-x`, true, false},
}

func regexPathIngress(paths ...string) *networking.Ingress {
	ing := &networking.Ingress{Spec: networking.IngressSpec{Rules: []networking.IngressRule{{Host: "a.example.com",
		IngressRuleValue: networking.IngressRuleValue{HTTP: &networking.HTTPIngressRuleValue{}}}}}}
	for _, p := range paths {
		ing.Spec.Rules[0].HTTP.Paths = append(ing.Spec.Rules[0].HTTP.Paths, networking.HTTPIngressPath{Path: p})
	}
	return ing
}

func TestValidateRegexPaths(t *testing.T) {
	for _, c := range regexPathCases {
		err := ValidateRegexPaths(regexPathIngress(c.path))
		if (err != nil) != c.refused {
			t.Errorf("%q: refused %v (%v), want %v", c.path, err != nil, err, c.refused)
		}
		if c.nginxAccept && err != nil && namedGroup(c.path) == "" {
			t.Errorf("%q: nginx accepts it, the check must not refuse it", c.path)
		}
		if err != nil && !strings.Contains(err.Error(), "a.example.com") {
			t.Errorf("%q: the error should name the host: %v", c.path, err)
		}
	}
	// all bad paths of an Ingress are reported, the good ones not
	err := ValidateRegexPaths(regexPathIngress("/ok/(.*)", "/bad(", "/[x"))
	if err == nil || !strings.Contains(err.Error(), "/bad(") || !strings.Contains(err.Error(), "/[x") || strings.Contains(err.Error(), "/ok/") {
		t.Errorf("two bad paths: %v", err)
	}
	if ValidateRegexPaths(nil) != nil || ValidateRegexPaths(&networking.Ingress{}) != nil {
		t.Error("nil or empty Ingress")
	}
	// a named group: the error names the group and the variable nginx would make of it
	err = ValidateRegexPaths(regexPathIngress("/a/(?P<http_upgrade>x)"))
	if err == nil || !strings.Contains(err.Error(), `named capture group "http_upgrade"`) || !strings.Contains(err.Error(), "$http_upgrade") {
		t.Errorf("named group: %v", err)
	}
}
