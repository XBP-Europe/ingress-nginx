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
	"crypto/tls"
	"io"
	"net"
	"strings"
	"time"

	"github.com/onsi/ginkgo/v2"
	"github.com/stretchr/testify/assert"

	"k8s.io/ingress-nginx/test/e2e/framework"
)

// xbp: a TLS session from a host without client certificates, offered to a host that requires one, must not get
// a request through without a certificate (APISIX #14331: mTLS bypassed by resuming another host's session). nginx
// gives each server its own session ID context (it includes the client CA list), so OpenSSL makes such a client
// do a full handshake; this keeps that true, with session tickets on and off (the session cache is shared).

// oneSession offers the same client session state for every server name.
type oneSession struct{ state *tls.ClientSessionState }

func (o oneSession) Get(string) (*tls.ClientSessionState, bool) { return o.state, o.state != nil }
func (oneSession) Put(string, *tls.ClientSessionState)          {}

// tlsGet sends a GET for host over TLS to the controller's port 443 and returns the response's first line and
// whether the TLS session was resumed.
func tlsGet(addr, host string, cfg *tls.Config) (status string, resumed bool, err error) {
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 10 * time.Second}, "tcp", net.JoinHostPort(addr, "443"), cfg)
	if err != nil {
		return "", false, err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		return "", false, err
	}
	if _, err := io.WriteString(conn, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n"); err != nil {
		return "", false, err
	}
	b, err := io.ReadAll(conn) // reading also takes the TLS 1.3 session tickets in
	first, _, _ := strings.Cut(string(b), "\r\n")
	return first, conn.ConnectionState().DidResume, err
}

var _ = framework.IngressNginxDescribe("[Security] TLS session resumption onto a client-certificate host", func() {
	f := framework.NewDefaultFramework("tls-resumption")
	// plain: no client certificates; mtls and mtls2: client certificates of two different CAs
	const plain, mtls, mtls2 = "tls-resumption-plain", "tls-resumption-mtls", "tls-resumption-mtls2"
	var mtlsCfg, mtls2Cfg *tls.Config // with the host's client certificate

	ginkgo.BeforeEach(func() {
		f.NewEchoDeployment()
		ing := f.EnsureIngress(framework.NewSingleIngressWithTLS(plain, "/", plain, []string{plain}, f.Namespace, framework.EchoService, 80, nil))
		_, err := framework.CreateIngressTLSSecret(f.KubeClientSet, ing.Spec.TLS[0].Hosts, ing.Spec.TLS[0].SecretName, ing.Namespace)
		assert.Nil(ginkgo.GinkgoT(), err)
		for _, h := range []string{mtls, mtls2} {
			c, err := framework.CreateIngressMASecret(f.KubeClientSet, h, h, f.Namespace) // a CA of its own each
			assert.Nil(ginkgo.GinkgoT(), err)
			if h == mtls {
				mtlsCfg = c
			} else {
				mtls2Cfg = c
			}
			f.EnsureIngress(framework.NewSingleIngressWithTLS(h, "/", h, []string{h}, f.Namespace, framework.EchoService, 80, map[string]string{
				"nginx.ingress.kubernetes.io/auth-tls-secret":        f.Namespace + "/" + h,
				"nginx.ingress.kubernetes.io/auth-tls-verify-client": "on",
			}))
			f.WaitForNginxServer(h, func(server string) bool { return strings.Contains(server, "ssl_verify_client on;") })
		}
	})

	// session gets a session from host with cfg (its client certificate or none), and offers it to target without
	// a certificate: no request may get through, and the session must not be resumed
	refused := func(host string, cfg *tls.Config, target string) {
		cache := tls.NewLRUClientSessionCache(4)
		c := cfg.Clone()
		c.ServerName, c.ClientSessionCache = host, cache
		status, _, err := tlsGet(f.GetNginxIP(), host, c)
		assert.Nil(ginkgo.GinkgoT(), err)
		assert.Equal(ginkgo.GinkgoT(), "HTTP/1.1 200 OK", status, "%s with its own certificate", host)
		state, ok := cache.Get(host)
		if !ok {
			ginkgo.Skip("the controller issued no session for " + host + ": nothing to resume")
		}
		other := &tls.Config{ServerName: target, InsecureSkipVerify: true, ClientSessionCache: oneSession{state}} //nolint:gosec // the test's own certificates
		status, resumed, err := tlsGet(f.GetNginxIP(), target, other)
		if err == nil { // a failed handshake is a refusal too
			assert.NotEqual(ginkgo.GinkgoT(), "HTTP/1.1 200 OK", status, "%s's session on %s: resumed=%v", host, target, resumed)
			assert.False(ginkgo.GinkgoT(), resumed, "%s resumed %s's session", target, host)
		}
	}

	for _, tickets := range []string{"true", "false"} {
		ginkgo.It("should not let another host's session through without a client certificate, ssl-session-tickets "+tickets, func() {
			f.UpdateNginxConfigMapData("ssl-session-tickets", tickets)
			want := map[string]string{"true": "ssl_session_tickets on;", "false": "ssl_session_tickets off;"}[tickets]
			f.WaitForNginxConfiguration(func(cfg string) bool { return strings.Contains(cfg, want) })

			noCert := &tls.Config{InsecureSkipVerify: true} //nolint:gosec // the test's own certificates
			refused(plain, noCert, mtls)                    // a session without a certificate
			refused(mtls, mtlsCfg, mtls2)                   // a session with a certificate of another CA (APISIX #14331)
			refused(mtls2, mtls2Cfg, mtls)                  // and the other way round
		})
	}
})
