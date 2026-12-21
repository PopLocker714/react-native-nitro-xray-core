//go:build diagnosticstest

package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/transport"
)

func TestCrossloomProbeRequiresHTTPSResponse(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ready":
			w.WriteHeader(http.StatusNoContent)
		case "/redirect":
			http.Redirect(w, r, "/ready", http.StatusFound)
		default:
			w.WriteHeader(http.StatusBadGateway)
		}
	}))
	defer server.Close()
	client := crossloomProbeClient(nil)
	client.Transport = server.Client().Transport
	ctx := context.Background()
	if err := probeCrossloomTraffic(ctx, client, server.URL+"/ready"); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"/redirect", "/failed"} {
		if err := probeCrossloomTraffic(ctx, client, server.URL+path); err == nil {
			t.Fatalf("%s incorrectly reported ready", path)
		}
	}
	canceled, cancel := context.WithCancel(ctx)
	cancel()
	if err := probeCrossloomTraffic(canceled, client, server.URL+"/ready"); !errors.Is(err, context.Canceled) {
		t.Fatalf("canceled probe returned %v", err)
	}
}

func TestCrossloomStreamHalfClosesWrappedTunConnection(t *testing.T) {
	listener, err := net.ListenTCP("tcp", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	peer, err := net.DialTCP("tcp", nil, listener.Addr().(*net.TCPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	if err := peer.SetDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	local, err := listener.AcceptTCP()
	if err != nil {
		t.Fatal(err)
	}
	defer local.Close()
	stream := newCrossloomStream(&transport.Link{
		Reader: &buf.TimeoutWrapperReader{Reader: buf.NewReader(local)},
		Writer: &buf.SequentialWriter{Writer: local},
	})
	defer stream.Close()
	if _, err := stream.Write([]byte("response")); err != nil {
		t.Fatal(err)
	}
	if err := stream.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	response, err := io.ReadAll(peer)
	if err != nil || string(response) != "response" {
		t.Fatalf("peer did not get response followed by EOF: %q, %v", response, err)
	}
	if _, err := peer.Write([]byte("ack")); err != nil {
		t.Fatal(err)
	}
	ack := make([]byte, 3)
	if _, err := io.ReadFull(stream, ack); err != nil || string(ack) != "ack" {
		t.Fatalf("the read half should remain open: %q, %v", ack, err)
	}
}
