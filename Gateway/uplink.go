//go:build (direct || restricted) && !link

package main

import (
	"net"
	"net/netip"
	"syscall"
	"time"

	"app-cage/gateway/internal/policy"
)

var adapter string

func dial(target netip.AddrPort) (stream, error) {
	if !policy.Public(target.Addr()) || !allowed(target) {
		return nil, errDenied
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	for _, local := range addrs {
		if network, ok := local.(*net.IPNet); ok && network.Contains(target.Addr().AsSlice()) {
			return nil, errDenied
		}
	}
	d := net.Dialer{Timeout: 12 * time.Second}
	if adapter != "" {
		iface, err := net.InterfaceByName(adapter)
		if err != nil || iface.Flags&net.FlagUp == 0 {
			return nil, errDenied
		}
		d.Control = func(_, _ string, raw syscall.RawConn) error {
			var bindErr error
			err := raw.Control(func(fd uintptr) {
				bindErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, iface.Index)
			})
			if err != nil {
				return err
			}
			return bindErr
		}
	}
	conn, err := d.Dial("tcp4", target.String())
	if err != nil {
		return nil, err
	}
	return conn.(*net.TCPConn), nil
}
