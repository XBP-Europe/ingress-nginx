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

package parser

import (
	"regexp"
	"strings"
	"testing"
	"unicode"
)

// xbp patch 0021: the annotation validators under go test -fuzz (distribution/go-tests/run-go-fuzz.sh,
// nightly). A value a validator accepts goes into nginx.conf: it must be ASCII (Go's case folding let
// (?i) classes accept U+212A KELVIN SIGN for k and U+017F LONG S for s, which nginx then refuses, a refused
// configuration for every host) and hold nothing that ends a directive, quotes or comments (; " ' ` #), no
// line break, tab or NUL. Spaces, braces and backslashes are left to the validators' own rules.
func FuzzValidators(f *testing.F) {
	for _, s := range []string{
		"1k", "10M", "0", "100m", "1K", "1K", "8K", "/path", "/a/$1/b", "~^www\\d+\\.example\\.com$", "*.example.com",
		"a;b", "$host", "${host}", "X-Foo, X-Bar", "http://a.example.com:8080/x?y=z&w=1", "ns/name", "a\nb", "a\rb",
		"CN=example", "10.0.0.0/8, 192.168.0.0/16", "5s", "ſ", "a b",
	} {
		f.Add(s)
	}
	regexes := map[string]*regexp.Regexp{
		"IsValidRegex": IsValidRegex, "SizeRegex": SizeRegex, "URLIsValidRegex": URLIsValidRegex,
		"BasicCharsRegex": BasicCharsRegex, "ExtendedCharsRegex": ExtendedCharsRegex, "CharsWithSpace": CharsWithSpace,
		"NGINXVariable": NGINXVariable, "RegexPathWithCapture": RegexPathWithCapture,
		"HeadersVariable": HeadersVariable, "URLWithNginxVariableRegex": URLWithNginxVariableRegex,
	}
	check := func(t *testing.T, who, value string) {
		for _, r := range value {
			if r > unicode.MaxASCII {
				t.Fatalf("%s accepted %q: %U is no ASCII", who, value, r)
			}
			if strings.ContainsRune(";\"'`#\n\r\t\x00", r) {
				t.Fatalf("%s accepted %q: %q ends, quotes or comments a directive", who, value, r)
			}
		}
	}
	f.Fuzz(func(t *testing.T, s string) {
		for name, re := range regexes {
			for _, removeSpace := range []bool{false, true} {
				if ValidateRegex(re, removeSpace)(s) == nil {
					v := s
					if removeSpace {
						v = strings.ReplaceAll(s, " ", "")
					}
					check(t, name, v)
				}
			}
		}
		if ValidateServerName(s) == nil {
			check(t, "ValidateServerName", strings.TrimSpace(s))
		}
		if ValidateArrayOfServerName(s) == nil {
			for _, n := range strings.Split(s, ",") {
				check(t, "ValidateArrayOfServerName", strings.TrimSpace(n))
			}
		}
		_ = ValidateCIDRs(s)
		_ = ValidateDuration(s)
		_ = CommonNameAnnotationValidator(s)
		_, _ = StringToURL(s)
	})
}
