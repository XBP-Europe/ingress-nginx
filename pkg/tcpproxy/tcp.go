/*
Copyright 2017 The Kubernetes Authors.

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

package tcpproxy

import (
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"time"

	"k8s.io/klog/v2"

	"pault.ag/go/sniff/parser"
)

// TCPServer describes a server that works in passthrough mode.
type TCPServer struct {
	Hostname      string
	IP            string
	Port          int
	ProxyProtocol bool
}

// TCPProxy describes the passthrough servers and a default as catch all.
type TCPProxy struct {
	ServerList []*TCPServer
	Default    *TCPServer
}

var (
	tlsHeaderLength     = 5
	tlsMaxMessageLength = 16384
)

// tlsRecordTypeHandshake is the TLS record content type of a handshake
// message, such as the ClientHello.
const tlsRecordTypeHandshake = 0x16

// Get returns the TCPServer to use for a given host.
func (p *TCPProxy) Get(host string) *TCPServer {
	if p.ServerList == nil {
		return p.Default
	}

	for _, s := range p.ServerList {
		if s.Hostname == host {
			return s
		}
	}

	return p.Default
}

// getHostname extracts the SNI hostname from a TLS ClientHello. It is a
// variable so that tests can replace it.
var getHostname = parser.GetHostname

// clientHelloDeadline bounds the wait for the ClientHello, as nginx's
// ssl_handshake_timeout does.
const clientHelloDeadline = 60 * time.Second

// readClientHello reads the client's first TLS record, its ClientHello, into
// buf: what the first Read returns and, for a TLS handshake record, more until
// the record is complete (at most buf). One Read is often not enough: with a
// post-quantum key share (X25519MLKEM768) the ClientHello is larger than a TCP
// segment, and the SNI parser cannot read the extensions of a record cut short,
// so such a connection would go to the default server. Anything that is not a
// TLS handshake is returned as the first Read returned it.
func readClientHello(conn net.Conn, buf []byte) (int, error) {
	n, err := conn.Read(buf)
	if err != nil || n == 0 || buf[0] != tlsRecordTypeHandshake {
		return n, err
	}
	for n < tlsHeaderLength && err == nil { // the header holds the record's length
		var m int
		m, err = conn.Read(buf[n:tlsHeaderLength])
		n += m
	}
	if err != nil {
		return n, err
	}
	want := min(tlsHeaderLength+int(binary.BigEndian.Uint16(buf[3:tlsHeaderLength])), len(buf))
	for n < want && err == nil {
		var m int
		m, err = conn.Read(buf[n:want])
		n += m
	}
	return n, err
}

// Handle reads enough information from the connection to extract the hostname
// and open a connection to the passthrough server.
func (p *TCPProxy) Handle(conn net.Conn) {
	// Handle runs in a goroutine of its own with no other recover, and the
	// ClientHello parser can panic on malformed input, which would end the
	// controller. Registered first, this runs last: the deferred Close calls
	// below still run while the panic unwinds, and a panic in one of them is
	// recovered here too.
	defer func() {
		if r := recover(); r != nil {
			klog.Warningf("recovered from a panic while handling an SSL passthrough connection from %v: %v", conn.RemoteAddr(), r)
		}
	}()
	defer conn.Close()
	// It appears that the ClientHello must fit into *one* TLSPlaintext message:
	// When a client first connects to a server, it is REQUIRED to send the ClientHello as its first TLS message.
	// Source: https://datatracker.ietf.org/doc/html/rfc8446#section-4.1.2

	// length:  The length (in bytes) of the following TLSPlaintext.fragment. The length MUST NOT exceed 2^14 bytes.
	// An endpoint that receives a record that exceeds this length MUST terminate the connection with a "record_overflow" alert.
	// Source: https://datatracker.ietf.org/doc/html/rfc8446#section-5.1
	// bytes 0  : content type
	// bytes 1-2: legacy version
	// bytes 3-4: length
	// bytes 5+ : message
	// https://en.wikipedia.org/wiki/Transport_Layer_Security#TLS_record
	// Thus, we need to allocate 5 + 16384 bytes
	data := make([]byte, tlsHeaderLength+tlsMaxMessageLength)

	// xbp: the whole ClientHello record, not only the first Read (readClientHello), within a deadline. A read
	// that ends early (the deadline, the client closing) still passes on what came, as a single Read did.
	if err := conn.SetReadDeadline(time.Now().Add(clientHelloDeadline)); err != nil {
		klog.V(4).ErrorS(err, "Error setting a read deadline on the connection")
	}
	length, err := readClientHello(conn, data)
	if derr := conn.SetReadDeadline(time.Time{}); derr != nil {
		klog.V(4).ErrorS(derr, "Error clearing the read deadline of the connection")
	}
	if length == 0 {
		klog.V(4).ErrorS(err, "Error reading data from the connection")
		return
	}
	if err != nil {
		klog.V(4).InfoS("ClientHello incomplete", "bytes", length, "error", err)
	}

	proxy := p.Default
	// xbp: only the bytes actually read; parsing the zero padding past them would match a stale or empty SNI.
	hostname, err := getHostname(data[:length])
	if err == nil {
		klog.V(4).InfoS("TLS Client Hello", "host", hostname)
		proxy = p.Get(hostname)
	}

	if proxy == nil {
		klog.V(4).InfoS("There is no configured proxy for SSL connections.")
		return
	}

	hostPort := net.JoinHostPort(proxy.IP, fmt.Sprintf("%v", proxy.Port))
	klog.V(4).InfoS("passing to", "hostport", hostPort)
	clientConn, err := net.Dial("tcp", hostPort)
	if err != nil {
		klog.V(4).ErrorS(err, "error dialing proxy", "ip", proxy.IP, "port", proxy.Port, "hostname", proxy.Hostname)
		return
	}
	defer clientConn.Close()

	if proxy.ProxyProtocol {
		// write out the Proxy Protocol header
		localAddr, ok := conn.LocalAddr().(*net.TCPAddr)
		if !ok {
			klog.Errorf("unexpected type: %T", conn.LocalAddr())
		}
		remoteAddr, ok := conn.RemoteAddr().(*net.TCPAddr)
		if !ok {
			klog.Errorf("unexpected type: %T", conn.RemoteAddr())
		}
		protocol := "UNKNOWN"
		if remoteAddr.IP.To4() != nil {
			protocol = "TCP4"
		} else if remoteAddr.IP.To16() != nil {
			protocol = "TCP6"
		}
		proxyProtocolHeader := fmt.Sprintf("PROXY %s %s %s %d %d\r\n", protocol, remoteAddr.IP.String(), localAddr.IP.String(), remoteAddr.Port, localAddr.Port)
		klog.V(4).InfoS("Writing Proxy Protocol", "header", proxyProtocolHeader)
		_, err = fmt.Fprint(clientConn, proxyProtocolHeader)
	}
	if err != nil {
		klog.ErrorS(err, "Error writing Proxy Protocol header")
		clientConn.Close()
	} else {
		_, err = clientConn.Write(data[:length])
		if err != nil {
			klog.Errorf("Error writing the first 4k of proxy data: %v", err)
			clientConn.Close()
		}
	}

	pipe(clientConn, conn)
}

func pipe(client, server net.Conn) {
	doCopy := func(s, c net.Conn, cancel chan<- bool) {
		//nolint:errcheck // No need to catch these errors
		io.Copy(s, c)
		cancel <- true
	}

	cancel := make(chan bool, 2)

	go doCopy(server, client, cancel)
	go doCopy(client, server, cancel)

	<-cancel
}
