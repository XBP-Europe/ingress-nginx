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

package annotations

// xbp patch 0022: the proxy buffer annotations of an Ingress, checked together with the ConfigMap's values for
// those it does not set (proxy.CheckBuffers), in the admission webhook and in the store.

import (
	"fmt"
	"strings"

	"k8s.io/ingress-nginx/internal/ingress/annotations/parser"
	"k8s.io/ingress-nginx/internal/ingress/annotations/proxy"
)

// CheckProxyBuffers returns an error if nginx would refuse the locations of ing for their proxy buffers. Only an
// Ingress that sets one of the annotations is checked: the ConfigMap's own values are (ReadConfig). Not checked:
// a canary Ingress, whose proxy settings are normally not used (the main Ingress's are; they are for a path of its
// own on a Service that an older Ingress uses as well, and nginx then refuses them as before), and a value that a
// snippet of this Ingress or the ConfigMap may set (not seen: the server-snippet of another Ingress of the host).
// allowSnippets is allow-snippet-annotations, configMapSnippets the ConfigMap's snippets of the http block,
// the servers and the locations.
func CheckProxyBuffers(ing *Ingress, allowSnippets bool, configMapSnippets ...string) error {
	if ing == nil || ing.Canary.Enabled || !setsProxyBuffers(ing.ObjectMeta.Annotations) {
		return nil
	}
	snippets := configMapSnippets
	if allowSnippets {
		snippets = append([]string{ing.ConfigurationSnippet, ing.ServerSnippet}, configMapSnippets...)
	}
	err := proxy.CheckBuffers(&proxy.Buffers{
		Number:                   ing.Proxy.BuffersNumber,
		Size:                     ing.Proxy.BufferSize,
		BusySize:                 ing.Proxy.BusyBuffersSize,
		MaxTempFileSize:          ing.Proxy.ProxyMaxTempFileSize,
		BusySizeElsewhere:        anyContains(snippets, "proxy_busy_buffers_size"),
		MaxTempFileSizeElsewhere: anyContains(snippets, "proxy_max_temp_file_size"),
	})
	if err != nil {
		return fmt.Errorf("the proxy buffer annotations, with the ConfigMap's values for those not set, would make nginx refuse every new configuration: %w", err)
	}
	return nil
}

func setsProxyBuffers(anns map[string]string) bool {
	for _, a := range proxy.BufferAnnotations {
		if _, ok := anns[parser.GetAnnotationWithPrefix(a)]; ok {
			return true
		}
	}
	return false
}

func anyContains(texts []string, s string) bool {
	for _, t := range texts {
		if strings.Contains(t, s) {
			return true
		}
	}
	return false
}
