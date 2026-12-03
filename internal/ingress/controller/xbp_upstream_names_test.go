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
	"time"

	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/tools/record"

	"k8s.io/ingress-nginx/internal/ingress/annotations"
	"k8s.io/ingress-nginx/internal/ingress/metric"
	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// collisionIngress is an Ingress in ns for host with one path to svc on port (a number, or a name if it does
// not parse as one), created age minutes ago.
func collisionIngress(ns, name, host, svc string, port any, age int) *ingress.Ingress {
	be := &networking.IngressServiceBackend{Name: svc}
	switch p := port.(type) {
	case int:
		be.Port.Number = int32(p)
	case string:
		be.Port.Name = p
	}
	pathType := networking.PathTypePrefix
	return &ingress.Ingress{Ingress: networking.Ingress{
		ObjectMeta: metav1.ObjectMeta{
			Namespace: ns, Name: name,
			CreationTimestamp: metav1.NewTime(time.Date(2026, 11, 26, 12, 0, 0, 0, time.UTC).Add(-time.Duration(age) * time.Minute)),
		},
		Spec: networking.IngressSpec{Rules: []networking.IngressRule{{
			Host: host,
			IngressRuleValue: networking.IngressRuleValue{HTTP: &networking.HTTPIngressRuleValue{
				Paths: []networking.HTTPIngressPath{{
					Path: "/", PathType: &pathType,
					Backend: networking.IngressBackend{Service: be},
				}},
			}},
		}}},
	}, ParsedAnnotations: &annotations.Ingress{}}
}

func ingressKeys(ings []*ingress.Ingress) []string {
	var keys []string
	for _, ing := range ings {
		keys = append(keys, ing.Namespace+"/"+ing.Name)
	}
	return keys
}

func TestUpstreamNameCollision(t *testing.T) {
	older := collisionIngress("team", "a", "a.example.com", "a-web", 80, 10)
	newer := collisionIngress("team-a", "b", "b.example.com", "web", 80, 5)
	if upstreamName("team", older.Spec.Rules[0].HTTP.Paths[0].Backend.Service) !=
		upstreamName("team-a", newer.Spec.Rules[0].HTTP.Paths[0].Backend.Service) {
		t.Fatal("test premise: both backends must get the name team-a-web-80")
	}

	kept, left := splitUpstreamNameCollisions([]*ingress.Ingress{older, newer})

	if got := strings.Join(ingressKeys(kept), " "); got != "team/a" {
		t.Errorf("served %q, want only the older team/a", got)
	}
	want := `backend team-a/web:80 would get the upstream name "team-a-web-80" of backend team/a-web:80 (Ingress team/a)`
	if left["team-a/b"] != want {
		t.Errorf("reason %q, want %q", left["team-a/b"], want)
	}
}

func TestUpstreamNameSharedBackendIsNoCollision(t *testing.T) {
	// The same Service in two Ingresses, and one Service by port number and by port name: no collision.
	ings := []*ingress.Ingress{
		collisionIngress("team", "a", "a.example.com", "web", 80, 10),
		collisionIngress("team", "b", "b.example.com", "web", 80, 5),
		collisionIngress("team", "c", "c.example.com", "web", "http", 1),
	}
	kept, left := splitUpstreamNameCollisions(ings)
	if len(kept) != 3 || len(left) != 0 {
		t.Errorf("served %v, left out %v; want all three served", ingressKeys(kept), left)
	}
}

func TestUpstreamNameCollisionWithinOneIngress(t *testing.T) {
	// Same namespace, named port: Service web-http port 80 and Service web port http-80 are both ns-web-http-80.
	ing := collisionIngress("team", "a", "a.example.com", "web-http", 80, 10)
	second := ing.Spec.Rules[0].HTTP.Paths[0]
	second.Path = "/other"
	second.Backend = networking.IngressBackend{Service: &networking.IngressServiceBackend{
		Name: "web", Port: networking.ServiceBackendPort{Name: "http-80"},
	}}
	ing.Spec.Rules[0].HTTP.Paths = append(ing.Spec.Rules[0].HTTP.Paths, second)

	kept, left := splitUpstreamNameCollisions([]*ingress.Ingress{ing})
	if len(kept) != 0 || !strings.Contains(left["team/a"], `of this Ingress would get the same upstream name "team-web-http-80"`) {
		t.Errorf("served %v, left out %v; want team/a left out", ingressKeys(kept), left)
	}
}

func TestUpstreamNameCollisionDefaultBackend(t *testing.T) {
	// spec.defaultBackend replaced the other namespace's upstream outright (createUpstreams ~1040).
	older := collisionIngress("team", "a", "a.example.com", "a-web", 80, 10)
	newer := &ingress.Ingress{Ingress: networking.Ingress{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team-a", Name: "catch-all", CreationTimestamp: metav1.Now()},
		Spec: networking.IngressSpec{DefaultBackend: &networking.IngressBackend{
			Service: &networking.IngressServiceBackend{Name: "web", Port: networking.ServiceBackendPort{Number: 80}},
		}},
	}}
	kept, left := splitUpstreamNameCollisions([]*ingress.Ingress{older, newer})
	if len(kept) != 1 || left["team-a/catch-all"] == "" {
		t.Errorf("served %v, left out %v; want team-a/catch-all left out", ingressKeys(kept), left)
	}
}

func TestUpstreamNameCollisionLeftOutDoesNotClaim(t *testing.T) {
	// b collides with a and is left out; c shares only b's other backend, so c is served.
	a := collisionIngress("team", "a", "a.example.com", "a-web", 80, 30)
	b := collisionIngress("team-a", "b", "b.example.com", "web", 80, 20)
	b.Spec.Rules[0].HTTP.Paths = append(b.Spec.Rules[0].HTTP.Paths, networking.HTTPIngressPath{
		Path: "/api", PathType: b.Spec.Rules[0].HTTP.Paths[0].PathType,
		Backend: networking.IngressBackend{Service: &networking.IngressServiceBackend{
			Name: "x-api", Port: networking.ServiceBackendPort{Number: 80},
		}},
	})
	c := collisionIngress("team-a-x", "c", "c.example.com", "api", 80, 10) // team-a-x-api-80, as b's /api

	kept, left := splitUpstreamNameCollisions([]*ingress.Ingress{a, b, c})
	if got := strings.Join(ingressKeys(kept), " "); got != "team/a team-a-x/c" {
		t.Errorf("served %q (left out %v), want team/a and team-a-x/c", got, left)
	}
}

func TestDropUpstreamNameCollisionsEventOnce(t *testing.T) {
	recorder := record.NewFakeRecorder(10)
	n := &NGINXController{recorder: recorder}
	older := collisionIngress("team", "a", "a.example.com", "a-web", 80, 10)
	newer := collisionIngress("team-a", "b", "b.example.com", "web", 80, 5)

	for sync := 1; sync <= 3; sync++ {
		kept := n.dropUpstreamNameCollisions([]*ingress.Ingress{older, newer})
		if len(kept) != 1 || kept[0] != older {
			t.Fatalf("sync %d: served %v, want team/a", sync, ingressKeys(kept))
		}
	}
	if len(recorder.Events) != 1 {
		t.Fatalf("%d events after three syncs, want 1", len(recorder.Events))
	}
	ev := <-recorder.Events
	if !strings.HasPrefix(ev, "Warning UpstreamNameCollision backend team-a/web:80 would get") ||
		!strings.Contains(ev, "is not served") {
		t.Errorf("event %q", ev)
	}

	// The older Ingress goes away: the newer one is served, and a new collision later gets a new event.
	if kept := n.dropUpstreamNameCollisions([]*ingress.Ingress{newer}); len(kept) != 1 {
		t.Fatalf("served %v after team/a was deleted, want team-a/b", ingressKeys(kept))
	}
	if len(n.upstreamCollisions) != 0 {
		t.Errorf("collisions %v, want none", n.upstreamCollisions)
	}
	n.dropUpstreamNameCollisions([]*ingress.Ingress{older, newer})
	if len(recorder.Events) != 1 {
		t.Errorf("%d events after the collision came back, want 1", len(recorder.Events))
	}
}

func TestCheckUpstreamNames(t *testing.T) {
	existing := []*ingress.Ingress{
		collisionIngress("team", "a", "a.example.com", "a-web", 80, 10),
		collisionIngress("team", "d", "d.example.com", "web", 80, 5),
	}

	// A new Ingress that collides is refused.
	err := checkUpstreamNames(&collisionIngress("team-a", "b", "b.example.com", "web", 80, 0).Ingress, existing)
	if err == nil || !strings.Contains(err.Error(), "of backend team/a-web:80 (Ingress team/a)") {
		t.Errorf("new colliding Ingress: %v, want refused", err)
	}

	// So is an update of an Ingress older than the one it would collide with (it would win the sync and take
	// the other off the controller).
	old := collisionIngress("team-a", "z", "z.example.com", "web", 80, 60)
	if err := checkUpstreamNames(&old.Ingress, existing); err == nil {
		t.Error("older colliding Ingress accepted, want refused")
	}

	// Another backend of the same Service, and an unrelated one, pass.
	for _, ing := range []*ingress.Ingress{
		collisionIngress("team", "e", "e.example.com", "a-web", 80, 0),
		collisionIngress("other", "f", "f.example.com", "web", 80, 0),
	} {
		if err := checkUpstreamNames(&ing.Ingress, existing); err != nil {
			t.Errorf("%v/%v refused: %v", ing.Namespace, ing.Name, err)
		}
	}
}

func TestGetBackendServersUpstreamNameCollision(t *testing.T) {
	// Without the patch the newer Ingress's host is routed to the older Ingress's upstream (another
	// namespace's Service); with it the newer Ingress is left out and its host gets no server.
	ctl := newNGINXController(t)
	ctl.metricCollector = metric.DummyCollector{}
	older := collisionIngress("team", "a", "a.example.com", "a-web", 80, 10)
	newer := collisionIngress("team-a", "b", "b.example.com", "web", 80, 5)

	_, servers := ctl.getBackendServers([]*ingress.Ingress{older, newer})
	routed := false
	for _, s := range servers {
		if s.Hostname == "b.example.com" && len(s.Locations) > 0 && s.Locations[0].Backend == "team-a-web-80" &&
			s.Locations[0].Ingress.Namespace == "team-a" {
			routed = true
		}
	}
	if !routed {
		t.Fatal("test premise: unpatched getBackendServers routes b.example.com to team-a-web-80")
	}

	_, servers = ctl.getBackendServers(ctl.dropUpstreamNameCollisions([]*ingress.Ingress{older, newer}))
	for _, s := range servers {
		if s.Hostname == "b.example.com" {
			t.Errorf("b.example.com is served (backend %v), want it left out", s.Locations[0].Backend)
		}
	}
}
