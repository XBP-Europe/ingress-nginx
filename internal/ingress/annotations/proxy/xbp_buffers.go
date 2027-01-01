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

// xbp patch 0022: nginx checks proxy_buffers, proxy_buffer_size, proxy_busy_buffers_size and
// proxy_max_temp_file_size of a location together, the annotations and the ConfigMap only each value's type.
// proxy-buffers-number: "2" alone, or a proxy-busy-buffers-size of 64k next to the default 4 buffers of 4k, made
// nginx refuse every new configuration, for every host, until the Ingress changed. CheckBuffers refuses what
// nginx refuses (ngx_http_proxy_merge_loc_conf, ngx_parse_size), and nothing else.

import (
	"errors"
	"fmt"
	"math"
	"regexp"
	"strconv"
	"strings"
)

// nginx's default for proxy_max_temp_file_size
const defaultMaxTempFileSize = 1024 * 1024 * 1024

// the values of proxy-max-temp-file-size the template writes (template.go, isValidByteSize); it leaves out the rest
var writtenMaxTempFileSize = regexp.MustCompile(`^\d+[kKmMgG]?$`)

// BufferAnnotations are the annotations CheckBuffers is about.
var BufferAnnotations = []string{
	proxyBuffersNumberAnnotation, proxyBufferSizeAnnotation, proxyBusyBuffersSizeAnnotation, proxyMaxTempFileSizeAnnotation,
}

// Buffers are the values the template writes into a location.
type Buffers struct {
	Number          int
	Size            string
	BusySize        string // empty: not written
	MaxTempFileSize string // empty, or no size ("10b"): not written
	// BusySizeElsewhere, MaxTempFileSizeElsewhere: a snippet sets the directive, so a location that does not
	// write it may inherit a value unknown here, and only nginx can check it
	BusySizeElsewhere        bool
	MaxTempFileSizeElsewhere bool
}

// CheckBuffers returns why nginx would refuse a location with b, or nil.
func CheckBuffers(b *Buffers) error {
	if b.Number < 2 {
		return fmt.Errorf("proxy-buffers-number is %d, nginx needs at least 2 buffers", b.Number)
	}
	size, err := nginxSize("proxy-buffer-size", b.Size)
	if err != nil {
		return err
	}
	if size == 0 {
		return errors.New("proxy-buffer-size is 0")
	}

	most := uint64(b.Number-1) * size //nolint:gosec // Number is at least 2; wraps like nginx's size_t
	busy := strings.TrimSpace(b.BusySize)
	switch {
	case busy != "":
		v, err := nginxSize("proxy-busy-buffers-size", busy)
		if err != nil {
			return err
		}
		if v < size || v > most {
			return fmt.Errorf("proxy-busy-buffers-size is %s, with %d buffers of %s (proxy-buffers-number, proxy-buffer-size) nginx needs %s",
				busy, b.Number, strings.TrimSpace(b.Size), between(size, most))
		}
	case !b.BusySizeElsewhere && 2*size > most:
		return fmt.Errorf("proxy-buffers-number is %d, without a proxy-busy-buffers-size (then twice proxy-buffer-size) nginx needs at least 3; or set proxy-busy-buffers-size to %s",
			b.Number, sizeString(size))
	}

	temp := strings.TrimSpace(b.MaxTempFileSize)
	if !writtenMaxTempFileSize.MatchString(temp) {
		if b.MaxTempFileSizeElsewhere || size <= defaultMaxTempFileSize {
			return nil
		}
		temp = "1024m"
	}
	v, err := nginxSize("proxy-max-temp-file-size", temp)
	if err != nil {
		return err
	}
	if v != 0 && v < size {
		return fmt.Errorf("proxy-max-temp-file-size is %s, nginx needs 0 (no temporary files) or at least proxy-buffer-size (%s)",
			temp, strings.TrimSpace(b.Size))
	}
	return nil
}

func between(least, most uint64) string {
	if least == most {
		return "exactly " + sizeString(least)
	}
	return fmt.Sprintf("%s to %s", sizeString(least), sizeString(most))
}

// nginxSize parses a size as nginx does (ngx_parse_size): digits, and k or m. Not g: nginx takes that for
// offsets only (client_max_body_size), and these four directives are sizes.
func nginxSize(name, s string) (uint64, error) {
	v := strings.TrimSpace(s)
	digits, scale := v, uint64(1)
	if v != "" {
		switch v[len(v)-1] {
		case 'k', 'K':
			digits, scale = v[:len(v)-1], 1024
		case 'm', 'M':
			digits, scale = v[:len(v)-1], 1024*1024
		}
	}
	n, err := strconv.ParseUint(digits, 10, 63)
	if err != nil || strings.HasPrefix(digits, "+") || n > math.MaxInt64/scale {
		return 0, fmt.Errorf("%s is %q, nginx takes a number of bytes here, or one with k or m", name, v)
	}
	return n * scale, nil
}

func sizeString(n uint64) string {
	switch {
	case n != 0 && n%(1024*1024) == 0:
		return strconv.FormatUint(n/(1024*1024), 10) + "m"
	case n != 0 && n%1024 == 0:
		return strconv.FormatUint(n/1024, 10) + "k"
	}
	return strconv.FormatUint(n, 10)
}
