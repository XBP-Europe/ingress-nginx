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

package controller

import (
	"strings"
	"testing"

	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"k8s.io/ingress-nginx/internal/ingress/annotations/parser"
	ngx_config "k8s.io/ingress-nginx/internal/ingress/controller/config"
	"k8s.io/ingress-nginx/internal/ingress/defaults"
	"k8s.io/ingress-nginx/internal/ingress/metric"
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// backendStore is the fake store with the ConfigMap's values for annotations an Ingress does not set.
type backendStore struct {
	fakeIngressStore
}

func (s *backendStore) GetDefaultBackend() defaults.Backend { return s.configuration.Backend }

// The admission webhook refuses proxy buffers nginx would refuse (xbp patch 0022).
func TestCheckIngressProxyBuffers(t *testing.T) {
	n := newNGINXController(t)
	n.metricCollector = metric.DummyCollector{}
	n.t = fakeTemplate{}
	n.store = &backendStore{fakeIngressStore{ingresses: []*ingress.Ingress{}, configuration: ngx_config.NewDefault()}}

	for anns, refused := range map[string]bool{
		"proxy-buffers-number=2":                             true,
		"proxy-busy-buffers-size=64k":                        true,
		"proxy-buffers-number=2 proxy-busy-buffers-size=4k":  false,
		"proxy-buffers-number=8 proxy-busy-buffers-size=16k": false,
	} {
		ing := &networking.Ingress{
			ObjectMeta: metav1.ObjectMeta{
				Name: "app", Namespace: "demo", UID: "2f9a1f0e-5f3b-4f56-8f0c-0a3f7b0c9d11", Annotations: map[string]string{},
			},
			Spec: networking.IngressSpec{Rules: []networking.IngressRule{{Host: "example.com"}}},
		}
		for _, a := range strings.Fields(anns) {
			k, v, _ := strings.Cut(a, "=")
			ing.Annotations[parser.GetAnnotationWithPrefix(k)] = v
		}
		err := n.CheckIngress(ing)
		if (err != nil) != refused {
			t.Errorf("%s: error %v, refused should be %v", anns, err, refused)
		}
		if err != nil && !strings.Contains(err.Error(), "proxy buffer annotations") {
			t.Errorf("%s: refused for another reason: %v", anns, err)
		}
	}
}
