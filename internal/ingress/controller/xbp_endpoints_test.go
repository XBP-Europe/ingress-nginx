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
	"reflect"
	"testing"

	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

func TestEndpointsOnly(t *testing.T) {
	ep := func(addr string) []ingress.Endpoint { return []ingress.Endpoint{{Address: addr, Port: "8080"}} }
	running := []*ingress.Backend{
		{Name: "moved", Endpoints: ep("10.0.0.1"), LoadBalancing: "round_robin"},
		{Name: "same", Endpoints: ep("10.0.0.2")},
		{Name: "gone", Endpoints: ep("10.0.0.3")},
	}
	before := []ingress.Endpoint{running[0].Endpoints[0]}
	next := []*ingress.Backend{
		{Name: "moved", Endpoints: ep("10.0.0.9"), LoadBalancing: "ewma"},
		{Name: "same", Endpoints: ep("10.0.0.2")},
		{Name: "new", Endpoints: ep("10.0.0.4")},
	}

	got, changed := endpointsOnly(running, next)

	if changed != 1 {
		t.Errorf("changed = %d, want 1", changed)
	}
	var names []string
	for _, b := range got {
		names = append(names, b.Name)
	}
	if !reflect.DeepEqual(names, []string{"moved", "same", "gone"}) {
		t.Errorf("backends %v, want the running ones only: [moved same gone]", names)
	}
	if got[0].Endpoints[0].Address != "10.0.0.9" {
		t.Errorf("moved backend has endpoint %s, want the new 10.0.0.9", got[0].Endpoints[0].Address)
	}
	if got[0].LoadBalancing != "round_robin" {
		t.Errorf("moved backend has load-balance %q, want the running round_robin (only endpoints change)", got[0].LoadBalancing)
	}
	if got[1] != running[1] || got[2] != running[2] {
		t.Error("unchanged and removed backends must be the running objects")
	}
	if !reflect.DeepEqual(running[0].Endpoints, before) {
		t.Error("the running backend was modified")
	}
}

func TestEndpointsOnlyNothingChanged(t *testing.T) {
	running := []*ingress.Backend{{Name: "a", Endpoints: []ingress.Endpoint{{Address: "10.0.0.1", Port: "80"}}}}
	if _, changed := endpointsOnly(running, running); changed != 0 {
		t.Errorf("changed = %d, want 0", changed)
	}
	if got, changed := endpointsOnly(nil, running); len(got) != 0 || changed != 0 {
		t.Errorf("no running backends: got %d backends, %d changed", len(got), changed)
	}
}
