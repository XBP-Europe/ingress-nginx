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

package security

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/onsi/ginkgo/v2"
	"github.com/stretchr/testify/assert"

	"k8s.io/ingress-nginx/test/e2e/framework"
)

// xbp: nginx selects the server (and its rules) by an absolute-form request line's host, but the backend is told
// the Host header (APISIX #14324). Such a mismatch is answered with 400 unless allow-host-mismatch is set.
var _ = framework.IngressNginxDescribe("[Security] Host header that differs from the request line", func() {
	f := framework.NewDefaultFramework("host-mismatch")
	const hostA, hostB = "host-mismatch-a", "host-mismatch-b"

	ginkgo.BeforeEach(func() {
		f.NewEchoDeployment()
		f.EnsureIngress(framework.NewSingleIngress(hostA, "/", hostA, f.Namespace, framework.EchoService, 80, nil))
		f.WaitForNginxServer(hostA, func(server string) bool { return strings.Contains(server, "server_name") })
	})

	ginkgo.It("should answer 400 to an absolute-form request whose Host names another host", func() {
		out, err := rawRequest(f.GetNginxIP(), "GET http://"+hostA+"/ HTTP/1.1\r\nHost: "+hostB+"\r\nConnection: close\r\n\r\n")
		assert.Nil(ginkgo.GinkgoT(), err)
		assert.True(ginkgo.GinkgoT(), strings.HasPrefix(out, "HTTP/1.1 400"), "response: %.200s", out)
		assert.NotContains(ginkgo.GinkgoT(), out, "host="+hostB)
	})

	ginkgo.It("should pass an absolute-form request whose Host matches, and Host in other case or with a port", func() {
		out, err := rawRequest(f.GetNginxIP(), "GET http://"+hostA+"/ HTTP/1.1\r\nHost: "+strings.ToUpper(hostA)+":80\r\nConnection: close\r\n\r\n")
		assert.Nil(ginkgo.GinkgoT(), err)
		assert.True(ginkgo.GinkgoT(), strings.HasPrefix(out, "HTTP/1.1 200"), "response: %.200s", out)

		f.HTTPTestClient().GET("/").WithHeader("Host", strings.ToUpper(hostA)+".:80").Expect().Status(http.StatusOK)
		f.HTTPTestClient().GET("/").WithHeader("Host", hostA).Expect().Status(http.StatusOK)
	})

	ginkgo.It("should pass the mismatch on with allow-host-mismatch, as before", func() {
		f.UpdateNginxConfigMapData("allow-host-mismatch", "true")
		f.WaitForNginxConfiguration(func(cfg string) bool { return !strings.Contains(cfg, "xbp_host_mismatch") })

		out, err := rawRequest(f.GetNginxIP(), "GET http://"+hostA+"/ HTTP/1.1\r\nHost: "+hostB+"\r\nConnection: close\r\n\r\n")
		assert.Nil(ginkgo.GinkgoT(), err)
		assert.True(ginkgo.GinkgoT(), strings.HasPrefix(out, "HTTP/1.1 200"), "response: %.200s", out)
		// the gap this closes: hostA's server answered, and its backend was told hostB
		assert.Contains(ginkgo.GinkgoT(), out, "host="+hostB)
	})
})

// rawRequest sends a request as written to the controller's port 80 and returns the whole response.
func rawRequest(addr, request string) (string, error) {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(addr, "80"), 10*time.Second)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		return "", err
	}
	if _, err := fmt.Fprint(conn, request); err != nil {
		return "", err
	}
	b, err := io.ReadAll(conn)
	return string(b), err
}
