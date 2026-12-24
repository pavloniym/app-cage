//go:build linux && arm64

package main

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"time"

	"app-cage/gateway/internal/policy"
	"golang.org/x/net/dns/dnsmessage"
)

// Only PID 1 uses this transport, before the host provides Xray credentials.
// The HTTPS name authenticates the resolver, but is never passed to a dialer.
func resolveServer(domain string) (netip.Addr, bool) {
	var invalid netip.Addr
	name, err := dnsmessage.NewName(domain + ".")
	if err != nil {
		return invalid, false
	}
	query := dnsmessage.Message{
		Header: dnsmessage.Header{RecursionDesired: true},
		Questions: []dnsmessage.Question{
			{Name: name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET},
		},
	}
	wire, err := query.Pack()
	if err != nil {
		return invalid, false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://cloudflare-dns.com/dns-query", bytes.NewReader(wire))
	if err != nil {
		return invalid, false
	}
	const format = "application/dns-message"
	req.Header.Set("Accept", format)
	req.Header.Set("Content-Type", format)
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp4", "1.1.1.1:443")
		},
		DisableCompression: true,
		ForceAttemptHTTP2:  true,
	}
	defer transport.CloseIdleConnections()
	// RoundTrip never follows redirects or consults the environment for proxies.
	response, err := transport.RoundTrip(req)
	if err != nil {
		return invalid, false
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK || response.Header.Get("Content-Type") != format {
		return invalid, false
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, 65536))
	var reply dnsmessage.Message
	if err != nil || len(data) >= 65536 || reply.Unpack(data) != nil ||
		!reply.Response || reply.Truncated || reply.ID != query.ID || reply.OpCode != query.OpCode ||
		reply.RCode != dnsmessage.RCodeSuccess || len(reply.Questions) != 1 || reply.Questions[0] != query.Questions[0] {
		return invalid, false
	}

	// Ignore unrelated addresses, including additional records. Bound alias loops.
	owner := name.String()
	for depth := 0; depth <= 16; depth++ {
		var next string
		for _, answer := range reply.Answers {
			if answer.Header.Class != dnsmessage.ClassINET || !strings.EqualFold(answer.Header.Name.String(), owner) {
				continue
			}
			switch record := answer.Body.(type) {
			case *dnsmessage.AResource:
				if ip := netip.AddrFrom4(record.A); policy.Public(ip) {
					return ip, true
				}
			case *dnsmessage.CNAMEResource:
				next = record.CNAME.String()
			}
		}
		if next == "" {
			break
		}
		owner = next
	}
	return invalid, false
}
