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

import (
	"testing"

	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"k8s.io/ingress-nginx/internal/ingress/annotations/parser"
	"k8s.io/ingress-nginx/internal/ingress/defaults"
	"k8s.io/ingress-nginx/internal/ingress/resolver"
)

type buffersCfg struct {
	resolver.Mock
	backend defaults.Backend
}

func (c buffersCfg) GetDefaultBackend() defaults.Backend { return c.backend }

func (buffersCfg) GetSecurityConfiguration() defaults.SecurityConfiguration {
	return defaults.SecurityConfiguration{AnnotationsRiskLevel: "Critical"}
}

func TestCheckProxyBuffers(t *testing.T) {
	def := defaults.Backend{ProxyBuffersNumber: 4, ProxyBufferSize: "4k", ProxyMaxTempFileSize: "1024m"}
	with := func(f func(*defaults.Backend)) defaults.Backend { b := def; f(&b); return b }
	for _, tc := range []struct {
		name        string
		anns        map[string]string
		backend     defaults.Backend
		noSnippets  bool
		cfgSnippets []string
		refused     bool
	}{
		{name: "no proxy buffer annotation", anns: map[string]string{"proxy-read-timeout": "10"}, backend: def},
		{
			name: "no proxy buffer annotation, a ConfigMap nginx would refuse: not this Ingress's fault",
			anns: map[string]string{"proxy-read-timeout": "10"}, backend: with(func(b *defaults.Backend) { b.ProxyBuffersNumber = 2 }),
		},
		{name: "2 buffers", anns: map[string]string{"proxy-buffers-number": "2"}, backend: def, refused: true},
		{name: "2 buffers and a busy size", anns: map[string]string{"proxy-buffers-number": "2", "proxy-busy-buffers-size": "4k"}, backend: def},
		{name: "a busy size above the default buffers", anns: map[string]string{"proxy-busy-buffers-size": "16k"}, backend: def, refused: true},
		{
			name: "the same busy size, more buffers in the ConfigMap",
			anns: map[string]string{"proxy-busy-buffers-size": "16k"}, backend: with(func(b *defaults.Backend) { b.ProxyBuffersNumber = 8 }),
		},
		{
			name: "a buffer size above the ConfigMap's busy size",
			anns: map[string]string{"proxy-buffer-size": "16k"}, backend: with(func(b *defaults.Backend) { b.ProxyBusyBuffersSize = "8k" }), refused: true,
		},
		{name: "a size in g", anns: map[string]string{"proxy-max-temp-file-size": "2g"}, backend: def, refused: true},
		{name: "a canary: its proxy settings are not used", anns: map[string]string{"proxy-buffers-number": "2", "canary": "true"}, backend: def},
		{
			name: "the busy size in the Ingress's snippet", backend: def,
			anns: map[string]string{"proxy-buffers-number": "2", "configuration-snippet": "proxy_busy_buffers_size 4k;"},
		},
		{
			name: "the same with snippets disabled", backend: def, noSnippets: true, refused: true,
			anns: map[string]string{"proxy-buffers-number": "2", "configuration-snippet": "proxy_busy_buffers_size 4k;"},
		},
		{
			name: "the busy size in the ConfigMap's http-snippet", backend: def, noSnippets: true,
			anns: map[string]string{"proxy-buffers-number": "2"}, cfgSnippets: []string{"proxy_busy_buffers_size 4k;"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ing := &networking.Ingress{ObjectMeta: metav1.ObjectMeta{Name: "foo", Namespace: "default", Annotations: map[string]string{}}}
			for k, v := range tc.anns {
				ing.Annotations[parser.GetAnnotationWithPrefix(k)] = v
			}
			parsed, err := NewAnnotationExtractor(buffersCfg{backend: tc.backend}).Extract(ing)
			if err != nil {
				t.Fatal(err)
			}
			if err := CheckProxyBuffers(parsed, !tc.noSnippets, tc.cfgSnippets...); (err != nil) != tc.refused {
				t.Errorf("error %v, refused should be %v", err, tc.refused)
			}
		})
	}
	if err := CheckProxyBuffers(nil, true); err != nil {
		t.Errorf("nil: %v", err)
	}
}
