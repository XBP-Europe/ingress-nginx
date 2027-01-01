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
	"strings"
	"testing"
)

func TestSanitizeProxyBuffers(t *testing.T) {
	type buffers struct {
		number           int
		size, busy, temp string
	}
	for _, tc := range []struct {
		name string
		conf map[string]string
		want buffers
		// the settings the message names as ignored; empty: no message
		ignored string
	}{
		{"defaults", nil, buffers{4, "4k", "", "1024m"}, ""},
		{"valid values", map[string]string{"proxy-buffers-number": "8", "proxy-buffer-size": "16k", "proxy-busy-buffers-size": "64k"}, buffers{8, "16k", "64k", "1024m"}, ""},
		{"2 buffers", map[string]string{"proxy-buffers-number": "2"}, buffers{4, "4k", "", "1024m"}, `proxy-buffers-number "2" of`},
		{"2 buffers of 16k: the size stays", map[string]string{"proxy-buffers-number": "2", "proxy-buffer-size": "16k"}, buffers{4, "16k", "", "1024m"}, `proxy-buffers-number "2" of`},
		{"2 buffers, one busy", map[string]string{"proxy-buffers-number": "2", "proxy-busy-buffers-size": "4k"}, buffers{2, "4k", "4k", "1024m"}, ""},
		{"2 buffers, the busy size in the http-snippet", map[string]string{"proxy-buffers-number": "2", "http-snippet": "proxy_busy_buffers_size 4k;"}, buffers{2, "4k", "", "1024m"}, ""},
		{"a busy size too large: only it goes", map[string]string{"proxy-buffer-size": "16k", "proxy-busy-buffers-size": "64k"}, buffers{4, "16k", "", "1024m"}, `proxy-busy-buffers-size "64k" of`},
		{"both wrong", map[string]string{"proxy-buffers-number": "1", "proxy-busy-buffers-size": "64k"}, buffers{4, "4k", "", "1024m"}, `proxy-busy-buffers-size "64k" and proxy-buffers-number "1" of`},
		{"temporary files too small", map[string]string{"proxy-buffer-size": "16k", "proxy-max-temp-file-size": "8k"}, buffers{4, "16k", "", "1024m"}, `proxy-max-temp-file-size "8k" of`},
		{"no size", map[string]string{"proxy-buffer-size": "lots", "proxy-buffers-number": "8"}, buffers{8, "4k", "", "1024m"}, `proxy-buffer-size "lots" of`},
		{"everything wrong", map[string]string{"proxy-buffer-size": "1g", "proxy-buffers-number": "0", "proxy-busy-buffers-size": "x", "proxy-max-temp-file-size": "1g"}, buffers{4, "4k", "", "1024m"}, "proxy-buffer-size"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := ReadConfig(tc.conf)
			if got := (buffers{cfg.ProxyBuffersNumber, cfg.ProxyBufferSize, cfg.ProxyBusyBuffersSize, cfg.ProxyMaxTempFileSize}); got != tc.want {
				t.Errorf("got %+v, want %+v", got, tc.want)
			}
			msg := strings.Join(cfg.IgnoredSettings, "\n")
			if tc.ignored == "" && msg != "" || !strings.Contains(msg, tc.ignored) {
				t.Errorf("message %q, want %q in it", msg, tc.ignored)
			}
		})
	}
	// the checksum decides about a reload: it must not depend on the message
	if a, b := ReadConfig(nil), ReadConfig(map[string]string{"proxy-buffers-number": "2"}); a.Checksum != b.Checksum {
		t.Errorf("an ignored value changes the checksum: %s, %s", a.Checksum, b.Checksum)
	}
}
