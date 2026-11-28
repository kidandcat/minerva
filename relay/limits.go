package main

import (
	"net"
	"net/http"
	"strings"
	"sync"
)

// Per-source caps, so one machine cannot fill the relay's rooms or tunnels for everybody (each
// install needs a host and a remote socket, and one tunnel; a household behind one NAT a few).
const (
	maxSocketsPerIP = 16
	maxTunnelsPerIP = 4
)

// perIP counts what each source address holds.
type perIP struct {
	mu sync.Mutex
	n  map[string]int
}

func newPerIP() *perIP { return &perIP{n: map[string]int{}} }

// take counts one more for ip, or says no when it already holds max.
func (c *perIP) take(ip string, max int) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.n[ip] >= max {
		return false
	}
	c.n[ip]++
	return true
}

func (c *perIP) give(ip string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.n[ip]--; c.n[ip] <= 0 {
		delete(c.n, ip)
	}
}

// clientIP is the address the request came from. Behind the local reverse proxy (Caddy, which
// sets X-Forwarded-For to the client it saw and drops what the client sent), that is the last
// X-Forwarded-For entry; a direct connection's own address is never overridden by a header.
func clientIP(req *http.Request) string {
	host, _, err := net.SplitHostPort(req.RemoteAddr)
	if err != nil {
		host = req.RemoteAddr
	}
	if ip := net.ParseIP(host); ip != nil && ip.IsLoopback() {
		if xff := req.Header.Values("X-Forwarded-For"); len(xff) > 0 {
			parts := strings.Split(xff[len(xff)-1], ",")
			if last := strings.TrimSpace(parts[len(parts)-1]); net.ParseIP(last) != nil {
				return last
			}
		}
	}
	return host
}
