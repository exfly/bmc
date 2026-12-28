//go:build linux && integration

package integration_test

import (
	"net"
	"net/http"
	"testing"
	"time"
)

func TestHostNetwork(t *testing.T) {
	for _, tc := range []struct {
		name    string
		options []string
	}{{"default", nil}, {"explicit", []string{"--network=host"}}} {
		t.Run(tc.name, func(t *testing.T) {
			s := newSuite(t)
			listener, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("host-network")) }), ReadHeaderTimeout: time.Second}
			defer server.Close()
			go server.Serve(listener)
			s.run(t, tc.options, "", "/bin/busybox", "wget", "-qO-", "http://"+listener.Addr().String()).check(t, 0, "host-network")
		})
	}
	for _, network := range []string{"bridge", "none", "invalid"} {
		t.Run("reject_"+network, func(t *testing.T) {
			s := newSuite(t)
			s.run(t, []string{"--network", network}, "", "/bin/true").checkCode(t, 125)
			if len(s.ids(t)) != 0 {
				t.Fatal("created container for unsupported network")
			}
		})
	}
}
