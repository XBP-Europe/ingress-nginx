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
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"testing"
	"time"

	"github.com/eapache/channels"
	corev1 "k8s.io/api/core/v1"
	networking "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/client-go/kubernetes/fake"

	"k8s.io/ingress-nginx/internal/ingress/controller/ingressclass"
)

// These tests run the store with its event handlers, against a fake API server: what happens to a refused Ingress
// when the ConfigMap changes (xbp patch 0022).

type runningStore struct {
	*k8sStore
	t      *testing.T
	client *fake.Clientset
}

func refusedConfigMap(version string, data map[string]string) *corev1.ConfigMap {
	return &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: "controller", Namespace: "ingress-nginx", ResourceVersion: version}, Data: data,
	}
}

func runStore(t *testing.T) *runningStore {
	t.Helper()
	client := fake.NewSimpleClientset(
		refusedConfigMap("1", nil),
		&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "demo", Labels: map[string]string{"watched": "yes"}}},
	)
	selector := labels.SelectorFromSet(labels.Set{"watched": "yes"})
	st, ok := New("", selector, "ingress-nginx/controller", "", "", "", 0, client, channels.NewRingChannel(1024), false, true,
		&ingressclass.Configuration{Controller: "k8s.io/ingress-nginx", AnnotationValue: "nginx", IgnoreIngressClass: true}, true).(*k8sStore)
	if !ok {
		t.Fatal("not a k8sStore")
	}
	stop := make(chan struct{})
	t.Cleanup(func() { close(stop) })
	st.Run(stop)
	return &runningStore{k8sStore: st, t: t, client: client}
}

func (r *runningStore) eventually(what string, cond func() bool) {
	r.t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if cond() {
			return
		}
	}
	r.t.Fatalf("timeout: %s", what)
}

func (r *runningStore) isRefused(key string) bool {
	_, ok := r.refused.Load(key)
	return ok
}

func (r *runningStore) inUse(key string) bool {
	_, err := r.getIngress(key)
	return err == nil
}

func (r *runningStore) setIngress(create bool, name, version, path, secret string, anns map[string]string) {
	r.t.Helper()
	ing := bufferIngress(version, anns)
	ing.Name = name
	ing.Annotations["kubernetes.io/ingress.class"] = "nginx"
	pathType := networking.PathTypeImplementationSpecific
	ing.Spec.Rules = []networking.IngressRule{{Host: "app.example.com", IngressRuleValue: networking.IngressRuleValue{
		HTTP: &networking.HTTPIngressRuleValue{Paths: []networking.HTTPIngressPath{{
			Path: path, PathType: &pathType,
			Backend: networking.IngressBackend{Service: &networking.IngressServiceBackend{Name: "s", Port: networking.ServiceBackendPort{Number: 80}}},
		}}},
	}}}
	if secret != "" {
		ing.Spec.TLS = []networking.IngressTLS{{Hosts: []string{"app.example.com"}, SecretName: secret}}
	}
	var err error
	if create {
		_, err = r.client.NetworkingV1().Ingresses("demo").Create(context.TODO(), ing, metav1.CreateOptions{})
	} else {
		_, err = r.client.NetworkingV1().Ingresses("demo").Update(context.TODO(), ing, metav1.UpdateOptions{})
	}
	if err != nil {
		r.t.Fatal(err)
	}
}

// allow8 changes the ConfigMap so that a busy size of 16k is valid.
func (r *runningStore) allow8() {
	r.t.Helper()
	cm := refusedConfigMap("2", map[string]string{"proxy-buffers-number": "8"})
	if _, err := r.client.CoreV1().ConfigMaps("ingress-nginx").Update(context.TODO(), cm, metav1.UpdateOptions{}); err != nil {
		r.t.Fatal(err)
	}
}

var busy16k = map[string]string{"proxy-busy-buffers-size": "16k"}

// Accepted after the ConfigMap's change, with the certificate that was created while the Ingress was refused.
func TestRefusedIngressAcceptedWithItsSecret(t *testing.T) {
	r := runStore(t)
	r.setIngress(true, "app", "10", "/", "tls", busy16k)
	r.eventually("refused", func() bool { return r.isRefused("demo/app") })

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "app.example.com"}, DNSNames: []string{"app.example.com"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
	}
	cert, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.client.CoreV1().Secrets("demo").Create(context.TODO(), &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Name: "tls", Namespace: "demo", ResourceVersion: "5"}, Type: corev1.SecretTypeTLS,
		Data: map[string][]byte{
			corev1.TLSCertKey:       pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert}),
			corev1.TLSPrivateKeyKey: pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}),
		},
	}, metav1.CreateOptions{}); err != nil {
		t.Fatal(err)
	}
	r.eventually("Secret in the informer's cache", func() bool { _, err := r.GetSecret("demo/tls"); return err == nil })

	r.allow8()
	r.eventually("in use after the ConfigMap change", func() bool { return r.inUse("demo/app") })
	r.eventually("its certificate loaded", func() bool { _, err := r.GetLocalSSLCert("demo/tls"); return err == nil })
	if r.isRefused("demo/app") {
		t.Error("still listed as refused")
	}
}

// What the handler of Ingress events leaves out stays out: a version with a path the deep inspection refuses, and an
// Ingress whose namespace is no longer watched.
func TestRefusedIngressStaysOut(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(r *runningStore)
	}{
		{"deep inspection", func(r *runningStore) {
			r.setIngress(false, "app", "11", "/etc/nginx/x", "", nil)
			r.eventually("the new version in the cache", func() bool {
				ing, err := r.listers.Ingress.ByKey("demo/app")
				return err == nil && ing.ResourceVersion == "11"
			})
		}},
		{"namespace", func(r *runningStore) {
			ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "demo", ResourceVersion: "11"}}
			if _, err := r.client.CoreV1().Namespaces().Update(context.TODO(), ns, metav1.UpdateOptions{}); err != nil {
				r.t.Fatal(err)
			}
			r.eventually("the namespace in the cache", func() bool {
				item, ok, err := r.listers.Namespace.GetByKey("demo")
				cur, isNS := item.(*corev1.Namespace)
				return ok && err == nil && isNS && len(cur.Labels) == 0
			})
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := runStore(t)
			r.setIngress(true, "app", "10", "/", "", busy16k)
			r.eventually("refused", func() bool { return r.isRefused("demo/app") })
			tc.change(r)
			r.allow8()
			r.eventually("the new ConfigMap read", func() bool { return r.GetBackendConfiguration().ProxyBuffersNumber == 8 })
			r.syncRefusedIngresses() // the handler's own call may still be running: wait for it, and do the same again
			if r.inUse("demo/app") {
				t.Error("in use, past the checks of the Ingress handler")
			}
		})
	}
}

func TestRefusedIngressDeleted(t *testing.T) {
	r := runStore(t)
	r.setIngress(true, "app", "10", "/", "", busy16k)
	r.eventually("refused", func() bool { return r.isRefused("demo/app") })
	if err := r.client.NetworkingV1().Ingresses("demo").Delete(context.TODO(), "app", metav1.DeleteOptions{}); err != nil {
		t.Fatal(err)
	}
	r.eventually("forgotten", func() bool { return !r.isRefused("demo/app") })
}
