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
	"encoding/json"
	"testing"
	"time"

	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"k8s.io/ingress-nginx/internal/ingress/annotations"
	"k8s.io/ingress-nginx/internal/ingress/annotations/canary"
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

type detRule struct {
	host, path string
	pathType   networking.PathType
	svc        string
}

func detIngress(name string, created time.Time, rules []detRule, anns *annotations.Ingress) *ingress.Ingress {
	ing := &ingress.Ingress{
		Ingress: networking.Ingress{
			ObjectMeta: metav1.ObjectMeta{Namespace: "det", Name: name, CreationTimestamp: metav1.NewTime(created)},
		},
		ParsedAnnotations: anns,
	}
	if ing.ParsedAnnotations == nil {
		ing.ParsedAnnotations = &annotations.Ingress{}
	}
	for _, r := range rules {
		pt := r.pathType
		ing.Spec.Rules = append(ing.Spec.Rules, networking.IngressRule{
			Host: r.host,
			IngressRuleValue: networking.IngressRuleValue{HTTP: &networking.HTTPIngressRuleValue{Paths: []networking.HTTPIngressPath{{
				Path: r.path, PathType: &pt,
				Backend: networking.IngressBackend{Service: &networking.IngressServiceBackend{
					Name: r.svc, Port: networking.ServiceBackendPort{Number: 80},
				}},
			}}}},
		})
	}
	return ing
}

// The model the controller builds from the same Ingresses must be the same every time: it decides whether nginx
// reloads (runningConfig.Equal), and the template renders it in order. Go randomizes map iteration on every
// range, so anything built by ranging over a map and not sorted afterwards shows up here as a difference between
// runs. The fixture has what orders: one host from two Ingresses, Exact and Prefix on one path, a canary, a
// wildcard host, a default backend and two Ingresses of the same second claiming one host and path.
func TestBackendServersAreDeterministic(t *testing.T) {
	t0 := time.Date(2026, 12, 31, 12, 0, 0, 0, time.UTC)
	prefix, exact := networking.PathTypePrefix, networking.PathTypeExact
	// in the store's order (sortIngressSlice: creation time, then namespace/name descending on a tie)
	ings := []*ingress.Ingress{
		{Ingress: networking.Ingress{
			ObjectMeta: metav1.ObjectMeta{Namespace: "det", Name: "default", CreationTimestamp: metav1.NewTime(t0)},
			Spec: networking.IngressSpec{DefaultBackend: &networking.IngressBackend{Service: &networking.IngressServiceBackend{
				Name: "fallback", Port: networking.ServiceBackendPort{Number: 80},
			}}},
		}, ParsedAnnotations: &annotations.Ingress{}},
		detIngress("shop-a", t0.Add(time.Second), []detRule{
			{"shop.example", "/api", prefix, "api"}, {"shop.example", "/static", prefix, "static"},
		}, nil),
		detIngress("shop-b", t0.Add(2*time.Second), []detRule{
			{"shop.example", "/", prefix, "web"}, {"shop.example", "/api/v2", exact, "api2"},
		}, nil),
		detIngress("login", t0.Add(3*time.Second), []detRule{
			{"login.example", "/login", exact, "login"}, {"login.example", "/login", prefix, "login-prefix"},
			{"login.example", "/", prefix, "web"},
		}, nil),
		detIngress("main", t0.Add(4*time.Second), []detRule{{"canary.example", "/", prefix, "main"}}, nil),
		detIngress("canary", t0.Add(5*time.Second), []detRule{{"canary.example", "/", prefix, "canary"}},
			&annotations.Ingress{Canary: canary.Config{Enabled: true, Weight: 20}}),
		detIngress("wild", t0.Add(6*time.Second), []detRule{
			{"*.wild.example", "/", prefix, "wild"}, {"a.wild.example", "/", prefix, "a"},
		}, nil),
		detIngress("dup-2", t0.Add(7*time.Second), []detRule{{"dup.example", "/", prefix, "two"}}, nil),
		detIngress("dup-1", t0.Add(7*time.Second), []detRule{{"dup.example", "/", prefix, "one"}}, nil),
	}

	n := newDynamicNginxController(t, testConfigMap)
	render := func() string {
		upstreams, servers := n.getBackendServers(ings)
		b, err := json.Marshal(struct {
			Upstreams []*ingress.Backend
			Servers   []*ingress.Server
		}{upstreams, servers})
		if err != nil {
			t.Fatalf("marshal: %v", err)
		}
		return string(b)
	}
	want := render()
	_, servers := n.getBackendServers(ings)
	if len(servers) < 6 {
		t.Fatalf("the fixture should give at least 6 servers, got %d", len(servers))
	}
	for i := 0; i < 30; i++ {
		if got := render(); got != want {
			t.Fatalf("run %d built a different model from the same Ingresses (first difference at byte %d)", i+2, firstDiff(got, want))
		}
	}
}

func firstDiff(a, b string) int {
	for i := 0; i < len(a) && i < len(b); i++ {
		if a[i] != b[i] {
			return i
		}
	}
	return min(len(a), len(b))
}
