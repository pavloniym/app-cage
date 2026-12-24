//go:build link && !restricted

package main

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"log"
	"net/netip"
	"os"
	"strconv"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// The second end of this process is a private virtual Ethernet segment.
// It has no host network interface, host port, default route or DNS server.
var privateStack *stack.Stack
var proxy tcpip.FullAddress

func initPolicy() {
	if len(os.Args) != 2 {
		log.Fatal("expected SOCKS port")
	}
	port, err := strconv.ParseUint(os.Args[1], 10, 16)
	if err != nil || port == 0 {
		log.Fatal("invalid SOCKS port")
	}
	lan := segment{tcpip.AddrFrom4([4]byte{192, 168, 238, 1}), tcpip.AddrFrom4([4]byte{192, 168, 238, 2}), true}
	privateStack = lan.start(os.Stdout)
	proxy = tcpip.FullAddress{NIC: 1, Addr: lan.client, Port: uint16(port)}
	go monitorTunnel()
}

// SOCKS5 CONNECT only, with numeric destinations. Even the DNS upstream
// must use this function. No fallback if the router VM or its proxy goes away.
func connectProxy(target netip.AddrPort, deadline time.Time) (*gonet.TCPConn, error) {
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	c, err := gonet.DialContextTCP(ctx, privateStack, proxy, ipv4.ProtocolNumber)
	if err != nil {
		return nil, err
	}
	if err := negotiate(c, target, deadline); err != nil {
		_ = c.Close()
		return nil, err
	}
	return c, nil
}

func negotiate(c *gonet.TCPConn, target netip.AddrPort, deadline time.Time) error {
	failure := errors.New("SOCKS connection refused")
	if err := c.SetDeadline(deadline); err != nil {
		return err
	}
	if _, err := c.Write([]byte{5, 1, 0}); err != nil {
		return err
	}
	var reply [4]byte
	if _, err := io.ReadFull(c, reply[:2]); err != nil || reply[0] != 5 || reply[1] != 0 {
		return failure
	}
	request := append([]byte{5, 1, 0, 1}, target.Addr().AsSlice()...)
	if _, err := c.Write(binary.BigEndian.AppendUint16(request, target.Port())); err != nil {
		return err
	}
	if _, err := io.ReadFull(c, reply[:]); err != nil || reply[0] != 5 || reply[1] != 0 || reply[2] != 0 {
		return failure
	}
	var length int64
	switch reply[3] {
	case 1:
		length = 4
	case 4:
		length = 16
	case 3:
		if _, err := io.ReadFull(c, reply[:1]); err != nil {
			return err
		}
		length = int64(reply[0])
	default:
		return failure
	}
	if _, err := io.CopyN(io.Discard, c, length+2); err != nil {
		return err
	}
	return c.SetDeadline(time.Time{})
}
