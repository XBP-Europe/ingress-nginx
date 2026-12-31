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

package store

import (
	"math/rand"
	"strings"
	"testing"
	"time"

	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"k8s.io/ingress-nginx/pkg/apis/ingress"
)

// The order of ListIngresses decides which Ingress wins a host and path that several claim, so it must not depend on
// the informer's order. Creation timestamps have second granularity, and Ingresses applied together (kubectl apply -f
// a directory, a Helm release) often share one: the tie needs a fixed order too.
func TestSortIngressSliceIsDeterministic(t *testing.T) {
	t0 := time.Date(2026, 12, 31, 12, 0, 0, 0, time.UTC)
	mk := func(ns, name string, offset time.Duration) *ingress.Ingress {
		return &ingress.Ingress{Ingress: networking.Ingress{ObjectMeta: metav1.ObjectMeta{
			Namespace: ns, Name: name, CreationTimestamp: metav1.NewTime(t0.Add(offset)),
		}}}
	}
	base := []*ingress.Ingress{
		mk("a", "old", -time.Hour),
		mk("a", "x", 0), mk("a", "y", 0), mk("b", "x", 0), mk("b", "a", 0), // one second, four Ingresses
		mk("c", "late", time.Second),
		mk("a", "later", time.Minute), mk("z", "later", time.Minute),
	}
	key := func(ings []*ingress.Ingress) string {
		names := make([]string, 0, len(ings))
		for _, ing := range ings {
			names = append(names, ing.Namespace+"/"+ing.Name)
		}
		return strings.Join(names, " ")
	}
	want := append([]*ingress.Ingress(nil), base...)
	sortIngressSlice(want)
	if got := key(want[:1]); got != "a/old" {
		t.Fatalf("the oldest Ingress must come first, got %v", key(want))
	}
	r := rand.New(rand.NewSource(1))
	for i := 0; i < 200; i++ {
		ings := append([]*ingress.Ingress(nil), base...)
		r.Shuffle(len(ings), func(a, b int) { ings[a], ings[b] = ings[b], ings[a] })
		sortIngressSlice(ings)
		if key(ings) != key(want) {
			t.Fatalf("order depends on the input order:\n got  %v\n want %v", key(ings), key(want))
		}
	}
}
