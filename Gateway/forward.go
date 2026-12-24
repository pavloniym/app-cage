package main

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/waiter"
)

var (
	resolver = netip.MustParseAddrPort("1.1.1.1:53")
	sessions = make(chan struct{}, 384)
	queries  = make(chan struct{}, 48)
	reserved = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"),
		netip.MustParsePrefix("192.0.0.0/24"), netip.MustParsePrefix("192.0.2.0/24"),
		netip.MustParsePrefix("192.88.99.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
		netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"),
		netip.MustParsePrefix("240.0.0.0/4"),
	}
)

var errDenied = errors.New("destination denied")

func status(err error) string {
	if errors.Is(err, errDenied) {
		return "blocked"
	}
	return "failed"
}

type stream interface {
	net.Conn
	CloseWrite() error
}

func public(ip netip.Addr) bool {
	if !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return false
	}
	for _, prefix := range reserved {
		if prefix.Contains(ip) {
			return false
		}
	}
	return true
}

func forwardTCP(req *tcp.ForwarderRequest) {
	select {
	case sessions <- struct{}{}:
		defer func() { <-sessions }()
	default:
		req.Complete(true)
		return
	}
	id := req.ID()
	target := netip.AddrPortFrom(netip.AddrFrom4(id.LocalAddress.As4()), id.LocalPort)
	if id.LocalAddress == router && id.LocalPort == 53 {
		target = resolver
	} else if !public(target.Addr()) || target.Port() == 0 {
		emit("TCP", target.String(), "blocked")
		req.Complete(true)
		return
	}
	remote, err := dial(target)
	if err != nil {
		emit("TCP", target.String(), status(err))
		req.Complete(true)
		return
	}
	emit("TCP", target.String(), "connected")
	defer remote.Close()
	var q waiter.Queue
	ep, tcpErr := req.CreateEndpoint(&q)
	req.Complete(tcpErr != nil)
	if tcpErr != nil {
		return
	}
	local := gonet.NewTCPConn(&q, ep)
	defer local.Close()
	done := make(chan struct{})
	go func() {
		_, _ = io.Copy(remote, local)
		_ = remote.CloseWrite()
		_ = remote.SetReadDeadline(time.Now().Add(60 * time.Second))
		close(done)
	}()
	_, _ = io.Copy(local, remote)
	_ = local.CloseWrite()
	_ = local.SetReadDeadline(time.Now().Add(15 * time.Second))
	select {
	case <-done:
	case <-time.After(16 * time.Second):
	}
}

// Translate guest UDP DNS to framed DNS over the exact same TCP policy.
// Neither the host resolver nor a host-side UDP socket is used.
func serveDNS(socket *gonet.UDPConn) {
	for {
		msg := make([]byte, 1500)
		n, addr, err := socket.ReadFrom(msg[2:])
		if err != nil {
			return
		}
		if n < 12 {
			continue
		}
		binary.BigEndian.PutUint16(msg, uint16(n))
		select {
		case queries <- struct{}{}:
			go func() {
				defer func() { <-queries }()
				domain := queryName(msg[2 : n+2])
				conn, err := dial(resolver)
				if err != nil {
					emit("DNS", domain, status(err))
					return
				}
				emit("DNS", domain, "connected")
				defer conn.Close()
				_ = conn.SetDeadline(time.Now().Add(8 * time.Second))
				if _, err = conn.Write(msg[:n+2]); err != nil {
					return
				}
				var size [2]byte
				if _, err = io.ReadFull(conn, size[:]); err != nil {
					return
				}
				length := int(binary.BigEndian.Uint16(size[:]))
				if length < 12 {
					return
				}
				if length > 1472 {
					// Ask macOS to retry over TCP instead of fragmenting the reply.
					msg[4] |= 0x82
					_, _ = socket.WriteTo(msg[2:n+2], addr)
					return
				}
				buf := make([]byte, length)
				if _, err = io.ReadFull(conn, buf); err == nil {
					_, _ = socket.WriteTo(buf, addr)
				}
			}()
		default:
		}
	}
}
