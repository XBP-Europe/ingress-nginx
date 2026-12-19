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
	"regexp/syntax"
	"strings"
	"testing"
)

// xbp patch 0021: ValidateRegexPaths under go test -fuzz (distribution/go-tests/run-go-fuzz.sh, nightly).
// Seeds: the cases above and the paths of NGINX Gateway Fabric's path_regex_test.go (Apache-2.0), which
// cover PCRE syntax around named groups: (?x) and (?#) comments, back-references, conditionals, classes.
// Properties:
//   - it never panics;
//   - a path in which Go's RE2 parser (independent of the check's own scanner) finds a named capture group is
//     refused, whatever else it holds;
//   - a path refused for a named group has one in some syntax PCRE reads ((?<, (?P<, (?') in it.
func FuzzValidateRegexPaths(f *testing.F) {
	for _, c := range regexPathCases {
		f.Add(c.path)
	}
	for _, p := range []string{
		`/(.*)`, `/(?<1>x)`, `/(?<a>x)(?<b>y)\k<b>\k<a>`, `/(?<a>x)(b)\k<a>`, `/(?<DEFINE>)(?(DEFINE)x)a`, `/(?<é>x)`,
		`/(?<id>foo)(?x)#(?<id>bar)`, `/(?<m>a)(?n)`, `/(?#(?<n>)(?<n>a)?(?(n)b|c)`, `/(?#(?<n>)a`, `/(?<n>a)?(?(<n>)b|c)`,
		`/(?<n>a)|(?<n>b)`, `/((?<n>a)b)(c)\k<n>`, `/(?<n>a)\g<-1>`, `/(?<n>a)\g<n>`, `/(?<n>a)\g'n'`, `/(?<n>a)[\k<n>]`,
		`/(?<n>a)(?P=n)1`, `/(?<n>a)(?x)#\k<n>(?P=n)`, `/[(?<n>](?'m'x)\g'm'`, `/\\\(?<n>x)`, `/(?<R>a)?(?(R)b|c)`,
		`/(?<uri>.*)`, `/(a)(?P<n>b)(?P=n)`, `/api/v[0-9]+`, `/(a)(?x)#\k<n>(?P=n)`, `/(a)?(?(1)b|c)`,
		// NGINX Gateway Fabric's seeds and cases (FuzzNginxRegexLocationPattern, path_regex_test.go, 2026-12)
		`/users/(?<id>[0-9]+)/\k<id>`, `/(?:\k<j>|(a)(a)(a)(a)(a)(a)(a)(a)(a)(?<j>b))+`, `/(a)(?<n>b)(c)\k<n>`,
		`/(?<n>a)\k<n>+`, `/(?n)(?<n>a)(b)\k<n>`,
	} {
		f.Add(p)
	}
	f.Fuzz(func(t *testing.T, path string) {
		err := ValidateRegexPaths(regexPathIngress(path))
		namedRefusal := err != nil && strings.Contains(err.Error(), "has the named capture group")
		if re, perr := syntax.Parse("^"+path, syntax.Perl); perr == nil && hasNamedCapture(re) && err == nil {
			t.Fatalf("%q: RE2 finds a named capture group, but the path was accepted", path)
		}
		if namedRefusal && !strings.Contains(path, "(?<") && !strings.Contains(path, "(?P<") && !strings.Contains(path, "(?'") {
			t.Fatalf("%q: refused for a named capture group it has no syntax for: %v", path, err)
		}
	})
}

func hasNamedCapture(re *syntax.Regexp) bool {
	if re.Op == syntax.OpCapture && re.Name != "" {
		return true
	}
	for _, s := range re.Sub {
		if hasNamedCapture(s) {
			return true
		}
	}
	return false
}
