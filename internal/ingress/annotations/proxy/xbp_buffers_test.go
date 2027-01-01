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

package proxy

import (
	"strings"
	"testing"
)

// The expected results are those of nginx 1.31.11 (nginx -t on a location with these values); the same comparison
// over 2,808 combinations found no difference.
var checkBuffersCases = []struct {
	name string
	b    Buffers
	want string // part of the error; empty: nginx accepts it
}{
	{"the defaults", Buffers{Number: 4, Size: "4k", MaxTempFileSize: "1024m"}, ""},
	{"2 buffers, busy size by default two of them", Buffers{Number: 2, Size: "4k"}, "nginx needs at least 3; or set proxy-busy-buffers-size to 4k"},
	{"2 buffers, one of them busy", Buffers{Number: 2, Size: "4k", BusySize: "4k"}, ""},
	{"2 buffers, one of them busy, other spelling", Buffers{Number: 2, Size: "4096", BusySize: "4K"}, ""},
	{"2 buffers, both busy", Buffers{Number: 2, Size: "4k", BusySize: "8k"}, "needs exactly 4k"},
	{"2 buffers, a snippet sets the busy size", Buffers{Number: 2, Size: "4k", BusySizeElsewhere: true}, ""},
	{"1 buffer", Buffers{Number: 1, Size: "4k", BusySize: "4k"}, "at least 2 buffers"},
	{"1 buffer, a snippet sets the busy size", Buffers{Number: 1, Size: "4k", BusySizeElsewhere: true}, "at least 2 buffers"},
	{"no buffer", Buffers{Number: 0, Size: "4k"}, "at least 2 buffers"},
	{"a negative number", Buffers{Number: -4, Size: "4k"}, "at least 2 buffers"},
	{"3 buffers", Buffers{Number: 3, Size: "4k"}, ""},
	{"all buffers but one busy", Buffers{Number: 4, Size: "4k", BusySize: "12k"}, ""},
	{"a byte more", Buffers{Number: 4, Size: "4k", BusySize: "12289"}, "needs 4k to 12k"},
	{"a busy size for other buffers", Buffers{Number: 4, Size: "4k", BusySize: "64k"}, "needs 4k to 12k"},
	{"less than one buffer busy", Buffers{Number: 4, Size: "8k", BusySize: "4k"}, "needs 8k to 24k"},
	{"larger buffers", Buffers{Number: 8, Size: "16k", BusySize: "64k", MaxTempFileSize: "1024m"}, ""},
	{"no temporary files", Buffers{Number: 4, Size: "16k", MaxTempFileSize: "0"}, ""},
	{"temporary files smaller than a buffer", Buffers{Number: 4, Size: "16k", MaxTempFileSize: "8k"}, "proxy-max-temp-file-size is 8k"},
	{"temporary files of a buffer", Buffers{Number: 4, Size: "16k", MaxTempFileSize: "16k"}, ""},
	{"temporary files in g", Buffers{Number: 4, Size: "4k", MaxTempFileSize: "2g"}, `proxy-max-temp-file-size is "2g"`},
	{"temporary files the template leaves out", Buffers{Number: 4, Size: "4k", MaxTempFileSize: "10b"}, ""},
	{"buffers above the default for temporary files", Buffers{Number: 4, Size: "1025m"}, "proxy-max-temp-file-size is 1024m"},
	{"the same, a snippet sets it", Buffers{Number: 4, Size: "1025m", MaxTempFileSizeElsewhere: true}, ""},
	{"a size in b", Buffers{Number: 4, Size: "4096b"}, `proxy-buffer-size is "4096b"`},
	{"a size in g", Buffers{Number: 4, Size: "1g"}, `proxy-buffer-size is "1g"`},
	{"a busy size in b", Buffers{Number: 4, Size: "4k", BusySize: "8192b"}, `proxy-busy-buffers-size is "8192b"`},
	{"an empty size", Buffers{Number: 4}, `proxy-buffer-size is ""`},
	{"a size of 0", Buffers{Number: 4, Size: "0k"}, "proxy-buffer-size is 0"},
	{"a signed size", Buffers{Number: 4, Size: "+4k"}, `proxy-buffer-size is "+4k"`},
	{"a size above nginx's limit", Buffers{Number: 4, Size: "9223372036854775807k"}, "proxy-buffer-size is"},
}

func TestCheckBuffers(t *testing.T) {
	for _, tc := range checkBuffersCases {
		t.Run(tc.name, func(t *testing.T) {
			err := CheckBuffers(&tc.b)
			switch {
			case err == nil && tc.want != "":
				t.Errorf("accepted, want an error with %q", tc.want)
			case err != nil && tc.want == "":
				t.Errorf("refused, nginx accepts it: %v", err)
			case err != nil && !strings.Contains(err.Error(), tc.want):
				t.Errorf("error %q, want %q in it", err, tc.want)
			}
		})
	}
}
