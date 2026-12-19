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

package settings

import (
	"crypto/tls"
	"net/http"
	"strings"

	"github.com/onsi/ginkgo/v2"
	"github.com/stretchr/testify/assert"

	"k8s.io/ingress-nginx/test/e2e/framework"
)

// xbp: an unknown group name in ssl-ecdh-curve no longer makes nginx -t refuse every new configuration. The
// controller writes nginx.conf only after nginx -t accepted it, so the sanitized value in nginx.conf shows that
// OpenSSL took it.
var _ = framework.DescribeSetting("[SSL] ssl-ecdh-curve with unknown group names", func() {
	f := framework.NewDefaultFramework("settings-ecdh-curve")
	host := "settings-ecdh-curve"
	var tlsConfig *tls.Config

	ginkgo.BeforeEach(func() {
		f.NewEchoDeployment()
		ing := f.EnsureIngress(framework.NewSingleIngressWithTLS(host, "/", host, []string{host}, f.Namespace, framework.EchoService, 80, nil))
		var err error
		tlsConfig, err = framework.CreateIngressTLSSecret(f.KubeClientSet, ing.Spec.TLS[0].Hosts, ing.Spec.TLS[0].SecretName, ing.Namespace)
		assert.Nil(ginkgo.GinkgoT(), err)
		framework.WaitForTLS(f.GetURL(framework.HTTPS), tlsConfig)
	})

	// a new Ingress after the change is served: the configuration is not stuck on the previous one
	newIngressServed := func(h string) {
		f.EnsureIngress(framework.NewSingleIngress(h, "/", h, f.Namespace, framework.EchoService, 80, nil))
		f.WaitForNginxServer(h, func(server string) bool { return strings.Contains(server, "server_name") })
		f.HTTPTestClient().GET("/").WithHeader("Host", h).Expect().Status(http.StatusOK)
	}

	ginkgo.It("should ignore an unknown name and keep the known ones", func() {
		// ssl-session-timeout marks the new configuration
		f.SetNginxConfigMapData(map[string]string{"ssl-ecdh-curve": "X25519:nosuchgroup", "ssl-session-timeout": "11m"})
		f.WaitForNginxConfiguration(func(cfg string) bool {
			return strings.Contains(cfg, "ssl_ecdh_curve X25519:?nosuchgroup;") && strings.Contains(cfg, "ssl_session_timeout 11m;")
		})

		x25519 := tlsConfig.Clone()
		x25519.CurvePreferences = []tls.CurveID{tls.X25519}
		f.HTTPTestClientWithTLSConfig(x25519).GET("/").WithURL(f.GetURL(framework.HTTPS)).WithHeader("Host", host).
			Expect().Status(http.StatusOK)
		newIngressServed("settings-ecdh-curve-known")
	})

	ginkgo.It("should fall back to auto when no name is known", func() {
		f.SetNginxConfigMapData(map[string]string{"ssl-ecdh-curve": "nosuch:typo", "ssl-session-timeout": "12m"})
		f.WaitForNginxConfiguration(func(cfg string) bool {
			return strings.Contains(cfg, "ssl_ecdh_curve auto;") && strings.Contains(cfg, "ssl_session_timeout 12m;")
		})

		f.HTTPTestClientWithTLSConfig(tlsConfig).GET("/").WithURL(f.GetURL(framework.HTTPS)).WithHeader("Host", host).
			Expect().Status(http.StatusOK)
		newIngressServed("settings-ecdh-curve-auto")
	})
})
