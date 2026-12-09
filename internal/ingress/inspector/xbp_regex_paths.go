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

// xbp patch 0016: a path that is no valid regular expression froze every reload. With
// use-regex or rewrite-target on any Ingress of a host, the template turns every location of that host into
// `location ~* "^<path>"`, and nginx's PCRE refuses the whole configuration for one bad path — accepted by the
// webhook before (kind 2026-11-26: `/zzbad(` → "pcre_compile() failed: missing )", no change went live for any
// host). NGINX Gateway Fabric compiles every regex path before rendering; this does the same for the paths
// that can become regexes, in the admission webhook and in the store.
//
// Named capture groups are refused too, though nginx accepts most of them: nginx makes each name a variable
// of the whole http block (NGF CVE-2026-136269). A group named like a built-in variable, (?<host>…) or
// (?<request_uri>…), or a name used twice makes nginx refuse every configuration; any other name defines a
// variable that replaces nginx's prefix variables of that name for every server: with (?<http_authorization>…)
// on one host, $http_authorization was empty for the requests of every other host (our image, 2026-12-09), and
// $http_upgrade, $cookie_<name> or $arg_<name> go the same way. Unnamed groups and $1, $2, … do the same work.

import (
	"errors"
	"fmt"
	"regexp/syntax"
	"strings"

	networking "k8s.io/api/networking/v1"
)

// pcreAlsoRejects lists the RE2 parse errors that PCRE reports too. RE2 (Go) refuses some valid PCRE —
// look-around, back-references, possessive quantifiers, \h, repeat counts above 1000 — so only these errors
// refuse a path; a path RE2 refuses for another reason is left to nginx, as before.
var pcreAlsoRejects = map[syntax.ErrorCode]bool{
	syntax.ErrMissingParen:          true, // "/a("
	syntax.ErrUnexpectedParen:       true, // "/a)"
	syntax.ErrMissingBracket:        true, // "/[a"
	syntax.ErrTrailingBackslash:     true, // "/a\"
	syntax.ErrMissingRepeatArgument: true, // "/a|*"
	syntax.ErrInvalidCharRange:      true, // "/[z-a]"
}

// ValidateRegexPaths returns an error for every path of ing that nginx would refuse as a location regex.
// A path of only letters, digits, ".", "_", "-" and "/" (what strict-validate-path-type allows for Exact and
// Prefix) is a valid regex as it is; every other path is checked, whatever its pathType, because another
// Ingress of the same host can switch the host to regex locations.
func ValidateRegexPaths(ing *networking.Ingress) error {
	if ing == nil {
		return nil
	}
	var err error
	for _, rule := range ing.Spec.Rules {
		if rule.HTTP == nil {
			continue
		}
		for _, p := range rule.HTTP.Paths {
			if p.Path == "" || validPathType.MatchString(p.Path) {
				continue
			}
			if e := nginxRegexError(p.Path); e != nil {
				err = errors.Join(err, fmt.Errorf("path %s of host %q is no valid regular expression (%v): as a regex location (use-regex or rewrite-target on any Ingress of the host) nginx would refuse every configuration", p.Path, rule.Host, e))
			} else if name := namedGroup(p.Path); name != "" {
				err = errors.Join(err, fmt.Errorf("path %s of host %q has the named capture group %q: as a regex location (use-regex or rewrite-target on any Ingress of the host) nginx would make $%s a variable of every server, overriding nginx's own variable of that name for every host or refusing every configuration; use an unnamed group and $1, $2, …", p.Path, rule.Host, name, name))
			}
		}
	}
	return err
}

// nginxRegexError returns the parse error of the regex the template renders for path ("^" + path), if PCRE
// would refuse it as well.
func nginxRegexError(path string) error {
	_, err := syntax.Parse("^"+path, syntax.Perl)
	var se *syntax.Error
	if errors.As(err, &se) && pcreAlsoRejects[se.Code] {
		return se
	}
	return nil
}

// namedGroup returns the name of the first named capture group of path, as PCRE reads it: (?<name>…),
// (?P<name>…) or (?'name'…). Look-behinds (?<=…) and (?<!…), escaped parentheses, \Q…\E and parentheses inside
// a character class are none.
func namedGroup(path string) string {
	inClass, quoted := false, false
	for i := 0; i < len(path); i++ {
		switch c := path[i]; {
		case quoted:
			if c == '\\' && i+1 < len(path) && path[i+1] == 'E' {
				quoted = false
				i++
			}
		case c == '\\':
			if i+1 < len(path) && path[i+1] == 'Q' {
				quoted = true
			}
			i++ // the escaped character
		case inClass:
			if c == ']' {
				inClass = false
			}
		case c == '[':
			inClass = true
			// a ] right after [ or [^ is a literal ]
			if i+1 < len(path) && path[i+1] == '^' {
				i++
			}
			if i+1 < len(path) && path[i+1] == ']' {
				i++
			}
		case c == '(' && strings.HasPrefix(path[i+1:], "?"):
			rest := path[i+2:]
			var end byte
			switch {
			case strings.HasPrefix(rest, "P<"):
				rest, end = rest[2:], '>'
			case strings.HasPrefix(rest, "<") && !strings.HasPrefix(rest, "<=") && !strings.HasPrefix(rest, "<!"):
				rest, end = rest[1:], '>'
			case strings.HasPrefix(rest, "'"):
				rest, end = rest[1:], '\''
			default:
				continue
			}
			if n := strings.IndexByte(rest, end); n > 0 {
				return rest[:n]
			}
		}
	}
	return ""
}
