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

package tcpproxy

import (
	"bytes"
	"crypto/tls"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"testing"
	"time"
)

// xbp: a ClientHello that arrives in more than one Read is routed by its SNI, not to the default server.

// pqClientHello returns the ClientHello record of a Go TLS client for host, with a post-quantum key share
// (X25519MLKEM768) as browsers send it, which makes it larger than a TCP segment.
func pqClientHello(t *testing.T, host string) []byte {
	t.Helper()
	srv, cli := net.Pipe()
	defer srv.Close()
	go func() {
		cfg := &tls.Config{ServerName: host, InsecureSkipVerify: true, CurvePreferences: []tls.CurveID{tls.X25519MLKEM768, tls.X25519}}
		_ = tls.Client(cli, cfg).Handshake()
		_ = cli.Close()
	}()
	_ = srv.SetReadDeadline(time.Now().Add(5 * time.Second))
	rec := make([]byte, tlsRecordHeaderLen)
	if _, err := io.ReadFull(srv, rec); err != nil {
		t.Fatalf("reading the ClientHello's record header: %v", err)
	}
	rec = append(rec, make([]byte, binary.BigEndian.Uint16(rec[3:tlsRecordHeaderLen]))...)
	if _, err := io.ReadFull(srv, rec[tlsRecordHeaderLen:]); err != nil {
		t.Fatalf("reading the ClientHello: %v", err)
	}
	if len(rec) < 1200 { // the ML-KEM-768 key share alone is 1184 bytes
		t.Fatalf("the ClientHello is %d bytes: no post-quantum key share", len(rec))
	}
	return rec
}

// backend listens on a local port, accepts one connection and sends what it reads (up to n bytes) to got.
func backend(t *testing.T, n int) (port int, got <-chan []byte) {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listening: %v", err)
	}
	t.Cleanup(func() { _ = l.Close() })
	ch := make(chan []byte, 1)
	go func() {
		c, err := l.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
		b := make([]byte, n)
		k, _ := io.ReadFull(c, b)
		ch <- b[:k]
	}()
	addr, ok := l.Addr().(*net.TCPAddr)
	if !ok {
		t.Fatalf("unexpected listener address %v", l.Addr())
	}
	return addr.Port, ch
}

func TestHandleRoutesClientHelloSplitAcrossReads(t *testing.T) {
	hello := pqClientHello(t, "b.example")
	// net.Pipe hands each Write to the reader on its own, so the first Read returns hello[:off] alone
	for _, off := range []int{1, 3, tlsRecordHeaderLen, 100, len(hello) / 2, len(hello) - 1} {
		t.Run(fmt.Sprintf("split at %d of %d", off, len(hello)), func(t *testing.T) {
			bPort, bGot := backend(t, len(hello))
			dPort, dGot := backend(t, len(hello))
			p := &TCPProxy{
				ServerList: []*TCPServer{{Hostname: "b.example", IP: "127.0.0.1", Port: bPort}},
				Default:    &TCPServer{Hostname: "default", IP: "127.0.0.1", Port: dPort},
			}
			srv, cli := net.Pipe()
			defer cli.Close()
			done := make(chan struct{})
			go func() {
				p.Handle(srv)
				close(done)
			}()
			_ = cli.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if _, err := cli.Write(hello[:off]); err != nil {
				t.Fatalf("writing the first part: %v", err)
			}
			if _, err := cli.Write(hello[off:]); err != nil {
				t.Fatalf("writing the rest: %v", err)
			}
			select {
			case got := <-bGot:
				if !bytes.Equal(got, hello) {
					t.Fatalf("b.example received %d bytes, not the %d-byte ClientHello", len(got), len(hello))
				}
			case got := <-dGot:
				t.Fatalf("routed to the default server (%d bytes), not to b.example", len(got))
			case <-time.After(5 * time.Second):
				t.Fatal("no backend received the ClientHello")
			}
			_ = cli.Close()
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Fatal("Handle did not return")
			}
		})
	}
}

// A connection that is not TLS is passed on after its first Read, as before: Handle does not wait for more.
func TestHandlePassesOnNonTLSAfterOneRead(t *testing.T) {
	dPort, dGot := backend(t, 5)
	p := &TCPProxy{Default: &TCPServer{Hostname: "default", IP: "127.0.0.1", Port: dPort}}
	srv, cli := net.Pipe()
	defer cli.Close()
	go p.Handle(srv)
	_ = cli.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if _, err := cli.Write([]byte("GET /")); err != nil {
		t.Fatalf("writing: %v", err)
	}
	select {
	case got := <-dGot:
		if string(got) != "GET /" {
			t.Fatalf("the default server received %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the default server received nothing: Handle waited for more than the first Read")
	}
}
