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
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/tools/record"

	"k8s.io/ingress-nginx/internal/ingress/annotations"
	"k8s.io/ingress-nginx/internal/ingress/annotations/parser"
)

func newRefusedStore() (*k8sStore, *record.FakeRecorder) {
	s := newStore()
	rec := record.NewFakeRecorder(10)
	s.recorder = rec
	s.handled = func(*networking.Ingress) bool { return true }
	s.annotations = annotations.NewAnnotationExtractor(s)
	s.setConfig(&corev1.ConfigMap{})
	return s, rec
}

func events(rec *record.FakeRecorder) string {
	var all []string
	for {
		select {
		case e := <-rec.Events:
			all = append(all, e)
		default:
			return strings.Join(all, "\n")
		}
	}
}

func bufferIngress(version string, anns map[string]string) *networking.Ingress {
	ing := &networking.Ingress{ObjectMeta: metav1.ObjectMeta{
		Name: "app", Namespace: "demo", ResourceVersion: version, Annotations: map[string]string{},
	}}
	for k, v := range anns {
		ing.Annotations[parser.GetAnnotationWithPrefix(k)] = v
	}
	return ing
}

// update is what the informer does: the Ingress goes into the lister, then it is parsed.
func update(t *testing.T, s *k8sStore, ing *networking.Ingress) {
	t.Helper()
	if err := s.listers.Ingress.Update(ing); err != nil {
		t.Fatal(err)
	}
	s.syncIngress(ing)
}

func TestRefusedProxyBuffers(t *testing.T) {
	s, rec := newRefusedStore()

	update(t, s, bufferIngress("1", map[string]string{"proxy-buffers-number": "8"}))
	if e := events(rec); e != "" {
		t.Errorf("unexpected events: %s", e)
	}

	// an update nginx would refuse: the last valid version stays
	update(t, s, bufferIngress("2", map[string]string{"proxy-buffers-number": "2"}))
	e := events(rec)
	if !strings.Contains(e, "Warning InvalidProxyBuffers") || !strings.Contains(e, "still serves this Ingress's last valid version") {
		t.Errorf("events %q", e)
	}
	got, err := s.listers.IngressWithAnnotation.ByKey("demo/app")
	if err != nil || got.ParsedAnnotations.Proxy.BuffersNumber != 8 {
		t.Errorf("the last valid version is not in use: %+v, %v", got, err)
	}

	// a valid update is taken again
	update(t, s, bufferIngress("3", map[string]string{"proxy-buffers-number": "3"}))
	if got, err = s.listers.IngressWithAnnotation.ByKey("demo/app"); err != nil || got.ParsedAnnotations.Proxy.BuffersNumber != 3 {
		t.Errorf("the valid update is not in use: %+v, %v", got, err)
	}
	if _, refused := s.refused.Load("demo/app"); refused || events(rec) != "" {
		t.Error("still refused after a valid update")
	}
}

func TestRefusedIngressAfterConfigMapChange(t *testing.T) {
	s, rec := newRefusedStore()

	// 16k busy with the ConfigMap's 4 buffers of 4k: refused, and never accepted before
	update(t, s, bufferIngress("1", map[string]string{"proxy-busy-buffers-size": "16k"}))
	if e := events(rec); !strings.Contains(e, "not served until it is valid") {
		t.Errorf("events %q", e)
	}
	s.syncRefusedIngresses()
	if _, err := s.listers.IngressWithAnnotation.ByKey("demo/app"); err == nil {
		t.Fatal("accepted with the same ConfigMap")
	}
	events(rec)

	// more buffers in the ConfigMap: valid now, without a change of the Ingress
	s.setConfig(&corev1.ConfigMap{Data: map[string]string{"proxy-buffers-number": "8"}})
	s.syncRefusedIngresses()
	if _, err := s.listers.IngressWithAnnotation.ByKey("demo/app"); err != nil {
		t.Errorf("not accepted after the ConfigMap change: %v", err)
	}
	if e := events(rec); e != "" {
		t.Errorf("unexpected events: %s", e)
	}

	// an update that needs the ConfigMap's 8 buffers, and the ConfigMap back to 4: the version in use becomes
	// invalid as well and stays; parsing it again (as for a Secret) must not hide that the update is refused
	s.setConfig(&corev1.ConfigMap{})
	update(t, s, bufferIngress("2", map[string]string{"proxy-busy-buffers-size": "20k"}))
	inUse, err := s.getIngress("demo/app")
	if err != nil || inUse.ResourceVersion != "1" {
		t.Fatalf("in use: %+v, %v", inUse, err)
	}
	inUse = inUse.DeepCopy()
	delete(inUse.Annotations, parser.GetAnnotationWithPrefix("proxy-busy-buffers-size"))
	s.syncIngress(inUse)
	if _, ok := s.refused.Load("demo/app"); !ok {
		t.Error("the refused update is forgotten")
	}
	events(rec)
	s.setConfig(&corev1.ConfigMap{Data: map[string]string{"proxy-buffers-number": "8"}})
	s.syncRefusedIngresses()
	if inUse, err = s.getIngress("demo/app"); err != nil || inUse.ResourceVersion != "2" {
		t.Errorf("the update is not in use after the ConfigMap change: %+v, %v", inUse, err)
	}
	if _, ok := s.refused.Load("demo/app"); ok {
		t.Error("the accepted update is still listed as refused")
	}

	// an Ingress deleted meanwhile is forgotten
	s.refused.Store("demo/gone", struct{}{})
	s.syncRefusedIngresses()
	if _, ok := s.refused.Load("demo/gone"); ok {
		t.Error("a deleted Ingress is still listed as refused")
	}
}

func TestIgnoredSettingEvent(t *testing.T) {
	s, rec := newRefusedStore()
	s.setConfig(&corev1.ConfigMap{Data: map[string]string{"proxy-buffers-number": "2"}})
	if e := events(rec); !strings.Contains(e, `Warning SettingIgnored proxy-buffers-number "2" of the ConfigMap ignored`) {
		t.Errorf("events %q", e)
	}
	if n := s.GetBackendConfiguration().ProxyBuffersNumber; n != 4 {
		t.Errorf("proxy-buffers-number %d, want the default 4", n)
	}
}

// An invalid annotation and a word of the blocklist (xbp patch 0023): an event instead of a log line only, the last
// valid version stays, and the Ingress is taken once the ConfigMap allows it.
func TestRefusedInvalidAnnotation(t *testing.T) {
	s, rec := newRefusedStore()
	update(t, s, bufferIngress("1", map[string]string{"proxy-buffer-size": "8k"}))
	update(t, s, bufferIngress("2", map[string]string{"proxy-buffer-size": "8k", "upstream-vhost": "two words"}))
	if e := events(rec); !strings.Contains(e, "Warning InvalidAnnotation") || !strings.Contains(e, "upstream-vhost contains invalid value") ||
		!strings.Contains(e, "still serves this Ingress's last valid version") {
		t.Errorf("events %q", e)
	}
	if inUse, err := s.getIngress("demo/app"); err != nil || inUse.ResourceVersion != "1" {
		t.Errorf("in use: %+v, %v", inUse, err)
	}

	s.setConfig(&corev1.ConfigMap{Data: map[string]string{"annotation-value-word-blocklist": "forbidden"}})
	update(t, s, bufferIngress("3", map[string]string{"upstream-vhost": "forbidden.example.com"}))
	if e := events(rec); !strings.Contains(e, "Warning InvalidAnnotation") || !strings.Contains(e, "contains invalid word forbidden") {
		t.Errorf("events %q", e)
	}
	s.setConfig(&corev1.ConfigMap{})
	s.syncRefusedIngresses()
	if inUse, err := s.getIngress("demo/app"); err != nil || inUse.ResourceVersion != "3" {
		t.Errorf("not in use after the ConfigMap change: %+v, %v", inUse, err)
	}
	if e := events(rec); e != "" {
		t.Errorf("unexpected events: %s", e)
	}
}
