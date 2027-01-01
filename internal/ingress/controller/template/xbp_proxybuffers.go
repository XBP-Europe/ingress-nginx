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

// xbp patch 0022: proxy buffer values of the ConfigMap that nginx would refuse.

import (
	"fmt"
	"strings"

	"k8s.io/klog/v2"

	"k8s.io/ingress-nginx/internal/ingress/annotations/proxy"
	"k8s.io/ingress-nginx/internal/ingress/controller/config"
)

// sanitizeProxyBuffers keeps the ConfigMap's proxy buffer values from failing every reload. nginx checks them
// together (proxy.CheckBuffers), and one refused value would stop every change on the controller; the default
// server's locations use them too, so it takes no Ingress. If nginx would refuse them, as few as possible go back
// to their defaults, proxy-buffer-size last: it decides how large a response header may be. Returns what was
// ignored and why, for the log and an event on the ConfigMap; nil if nothing was.
func sanitizeProxyBuffers(to *config.Configuration) []string {
	check := func(b *config.Configuration) error {
		elsewhere := func(directive string) bool {
			return strings.Contains(b.HTTPSnippet, directive) || strings.Contains(b.ServerSnippet, directive) ||
				strings.Contains(b.LocationSnippet, directive)
		}
		return proxy.CheckBuffers(&proxy.Buffers{
			Number: b.ProxyBuffersNumber, Size: b.ProxyBufferSize, BusySize: b.ProxyBusyBuffersSize,
			MaxTempFileSize:          b.ProxyMaxTempFileSize,
			BusySizeElsewhere:        elsewhere("proxy_busy_buffers_size"),
			MaxTempFileSizeElsewhere: elsewhere("proxy_max_temp_file_size"),
		})
	}
	refused := check(to)
	if refused == nil {
		return nil
	}

	def := config.NewDefault()
	settings := []struct {
		name  string
		value string
		reset func(*config.Configuration)
	}{
		{"proxy-max-temp-file-size", to.ProxyMaxTempFileSize, func(c *config.Configuration) { c.ProxyMaxTempFileSize = def.ProxyMaxTempFileSize }},
		{"proxy-busy-buffers-size", to.ProxyBusyBuffersSize, func(c *config.Configuration) { c.ProxyBusyBuffersSize = def.ProxyBusyBuffersSize }},
		{"proxy-buffers-number", fmt.Sprint(to.ProxyBuffersNumber), func(c *config.Configuration) { c.ProxyBuffersNumber = def.ProxyBuffersNumber }},
		{"proxy-buffer-size", to.ProxyBufferSize, func(c *config.Configuration) { c.ProxyBufferSize = def.ProxyBufferSize }},
	}
	// every set of them, one bit each, the buffer size in the later half; with all four the defaults are left
	for set := 1; set < 1<<len(settings); set++ {
		try := *to
		var ignored []string
		for i, s := range settings {
			if set&(1<<i) != 0 {
				s.reset(&try)
				ignored = append(ignored, fmt.Sprintf("%s %q", s.name, s.value))
			}
		}
		if check(&try) != nil {
			continue
		}
		to.ProxyMaxTempFileSize, to.ProxyBusyBuffersSize = try.ProxyMaxTempFileSize, try.ProxyBusyBuffersSize
		to.ProxyBuffersNumber, to.ProxyBufferSize = try.ProxyBuffersNumber, try.ProxyBufferSize
		msg := fmt.Sprintf("%s of the ConfigMap ignored (the default is used), nginx would refuse every configuration with it: %v",
			strings.Join(ignored, " and "), refused)
		klog.Warning(msg)
		return []string{msg}
	}
	return nil
}
