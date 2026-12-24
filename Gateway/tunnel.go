//go:build link && !restricted

package main

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/netip"
	"os"
	"sync"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
)

// Only the probe may connect while closed. A handshake started before a
// failure may not join the next session, even if the proxy has recovered.
var tunnel = struct {
	sync.Mutex
	online     bool
	generation uint64
	active     map[*gonet.TCPConn]struct{}
}{active: make(map[*gonet.TCPConn]struct{})}

type session struct{ *gonet.TCPConn }

func (s session) Close() error {
	tunnel.Lock()
	delete(tunnel.active, s.TCPConn)
	tunnel.Unlock()
	return s.TCPConn.Close()
}

func dial(target netip.AddrPort) (stream, error) {
	tunnel.Lock()
	online, generation := tunnel.online, tunnel.generation
	tunnel.Unlock()
	if !online {
		return nil, errDenied
	}
	conn, err := connectProxy(target, time.Now().Add(12*time.Second))
	if err != nil {
		return nil, err
	}
	tunnel.Lock()
	if !tunnel.online || generation != tunnel.generation {
		tunnel.Unlock()
		_ = conn.Close()
		return nil, errDenied
	}
	tunnel.active[conn] = struct{}{}
	tunnel.Unlock()
	return session{conn}, nil
}

func monitorTunnel() {
	first := true
	for {
		ok := probe()
		tunnel.Lock()
		changed := tunnel.online != ok
		tunnel.online = ok
		var expired map[*gonet.TCPConn]struct{}
		if changed && !ok {
			tunnel.generation++
			expired = tunnel.active
			tunnel.active = make(map[*gonet.TCPConn]struct{})
		}
		tunnel.Unlock()
		for conn := range expired {
			_ = conn.Close()
		}
		delay, state := 3*time.Second, "offline"
		if ok {
			delay, state = 10*time.Second, "online"
		}
		if first || changed {
			first = false
			// State transitions must not be dropped with sampled traffic logs.
			if json.NewEncoder(os.Stderr).Encode(event{"VPN", resolver.String(), state}) != nil {
				os.Exit(1)
			}
		}
		time.Sleep(delay)
	}
}

// A SOCKS CONNECT alone only confirms Xray's local listener. Require a real
// response from the same resolver used by the desktop, over that same SOCKS path.
func probe() bool {
	deadline := time.Now().Add(8 * time.Second)
	conn, err := connectProxy(resolver, deadline)
	if err != nil {
		return false
	}
	defer conn.Close()
	if conn.SetDeadline(deadline) != nil {
		return false
	}
	var prefix [2]byte
	if _, err := rand.Read(prefix[:]); err != nil {
		return false
	}
	query := dnsmessage.Message{
		Header: dnsmessage.Header{ID: binary.BigEndian.Uint16(prefix[:]), RecursionDesired: true},
		Questions: []dnsmessage.Question{
			{Name: dnsmessage.MustNewName("."), Type: dnsmessage.TypeNS, Class: dnsmessage.ClassINET},
		},
	}
	data, err := query.Pack()
	if err != nil {
		return false
	}
	binary.BigEndian.PutUint16(prefix[:], uint16(len(data)))
	if _, err := conn.Write(append(prefix[:], data...)); err != nil {
		return false
	}
	if _, err := io.ReadFull(conn, prefix[:]); err != nil {
		return false
	}
	size := binary.BigEndian.Uint16(prefix[:])
	if size < 12 || size > 4096 {
		return false
	}
	data = make([]byte, size)
	var reply dnsmessage.Message
	_, err = io.ReadFull(conn, data)
	return err == nil && reply.Unpack(data) == nil && reply.Response && !reply.Truncated &&
		reply.ID == query.ID && reply.OpCode == query.OpCode && reply.RCode == dnsmessage.RCodeSuccess &&
		len(reply.Questions) == 1 && reply.Questions[0] == query.Questions[0] && len(reply.Answers) > 0
}
