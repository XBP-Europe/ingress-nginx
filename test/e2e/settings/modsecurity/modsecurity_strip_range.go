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

package modsecurity

import (
	"net/http"
	"strings"

	"github.com/onsi/ginkgo/v2"
	"github.com/stretchr/testify/assert"

	"k8s.io/ingress-nginx/test/e2e/framework"
)

// xbp: with ModSecurity on, a proxied backend still receives the client's Range (ModSecurity-nginx removes it only
// from what nginx serves itself), and modsecurity-strip-range removes it.
var _ = framework.DescribeSetting("[Security] modsecurity-strip-range", func() {
	f := framework.NewDefaultFramework("modsecurity-strip-range")

	ginkgo.BeforeEach(func() {
		f.NewEchoDeployment()
	})

	request := func(host string) string {
		return f.HTTPTestClient().
			GET("/").
			WithHeader("Host", host).
			WithHeader("Range", "bytes=0-9").
			WithHeader("If-Range", `"xbp-range-etag"`).
			Expect().
			Status(http.StatusOK).
			Body().
			Raw()
	}

	ginkgo.It("should pass Range and If-Range to the backend without the setting", func() {
		host := "modsecurity-range-kept"
		f.SetNginxConfigMapData(map[string]string{"enable-modsecurity": "true"})
		f.EnsureIngress(framework.NewSingleIngress(host, "/", host, f.Namespace, framework.EchoService, 80, nil))
		f.WaitForNginxServer(host, func(server string) bool {
			return strings.Contains(server, "server_name") && !strings.Contains(server, "proxy_set_header Range")
		})

		body := request(host)
		assert.Contains(ginkgo.GinkgoT(), body, "range=bytes=0-9")
		assert.Contains(ginkgo.GinkgoT(), body, `if-range="xbp-range-etag"`)
	})

	ginkgo.It("should remove Range and If-Range where ModSecurity is on", func() {
		host := "modsecurity-range-stripped"
		f.SetNginxConfigMapData(map[string]string{"enable-modsecurity": "true", "modsecurity-strip-range": "true"})
		f.EnsureIngress(framework.NewSingleIngress(host, "/", host, f.Namespace, framework.EchoService, 80, nil))
		f.WaitForNginxServer(host, func(server string) bool {
			return strings.Contains(server, "server_name") && strings.Contains(server, "proxy_set_header Range")
		})

		body := request(host)
		assert.NotContains(ginkgo.GinkgoT(), body, "range=bytes=0-9")
		assert.NotContains(ginkgo.GinkgoT(), body, "xbp-range-etag")
	})

	ginkgo.It("should keep Range where the annotation switches ModSecurity off", func() {
		host := "modsecurity-range-off"
		f.SetNginxConfigMapData(map[string]string{"enable-modsecurity": "true", "modsecurity-strip-range": "true"})
		annotations := map[string]string{"nginx.ingress.kubernetes.io/enable-modsecurity": "false"}
		f.EnsureIngress(framework.NewSingleIngress(host, "/", host, f.Namespace, framework.EchoService, 80, annotations))
		f.WaitForNginxServer(host, func(server string) bool {
			return strings.Contains(server, "server_name") && strings.Contains(server, "modsecurity off;")
		})

		body := request(host)
		assert.Contains(ginkgo.GinkgoT(), body, "range=bytes=0-9")
	})
})
