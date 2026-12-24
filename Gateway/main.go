// Each VM gets its own unprivileged process and a connected Unix datagram
// socket on stdin. The two egress policies are compiled into separate binaries.
package main

import (
	"bytes"
	"context"
	"io"
	"log"
	"net"
	"os"
	"time"

	"github.com/insomniacslk/dhcp/dhcpv4"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

var (
	router    = tcpip.AddrFrom4([4]byte{192, 168, 237, 1})
	guest     = tcpip.AddrFrom4([4]byte{192, 168, 237, 2})
	routerMAC = tcpip.LinkAddress("\x02\x00\x00\x00\xed\x01")
)

func must(err tcpip.Error) {
	if err != nil {
		log.Fatal(err)
	}
}

type segment struct {
	host, client tcpip.Address
	private      bool
}

func main() {
	parent := os.Getppid()
	go func() {
		for range time.Tick(time.Second) {
			if parent <= 1 || os.Getppid() != parent {
				os.Exit(1)
			}
		}
	}()
	initPolicy()
	go logEvents()
	segment{router, guest, false}.start(os.Stdin)
	select {}
}

func (lan segment) start(wire *os.File) *stack.Stack {
	link := channel.New(512, 1500+header.EthernetMinimumSize, routerMAC)
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	must(s.CreateNIC(1, ethernet.New(link)))
	must(s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: lan.host, PrefixLen: 24},
	}, stack.AddressProperties{}))
	// Accept packets for external IPs and synthesize the return side of their
	// TCP sessions. IP forwarding and host network adapters are never enabled.

	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	if !lan.private {
		must(s.SetPromiscuousMode(1, true))
		must(s.SetSpoofing(1, true))
		s.SetTransportProtocolHandler(tcp.ProtocolNumber, tcp.NewForwarder(s, 0, 128, forwardTCP).HandlePacket)
		dns, err := gonet.DialUDP(s, &tcpip.FullAddress{NIC: 1, Addr: router, Port: 53}, nil, ipv4.ProtocolNumber)
		if err != nil {
			log.Fatal(err)
		}
		go serveDNS(dns)
	}
	go func() {
		for {
			pkt := link.ReadContext(context.Background())
			view := pkt.ToView()
			_, err := wire.Write(view.AsSlice())
			view.Release()
			pkt.DecRef()
			if err != nil {
				log.Fatal(err)
			}
		}
	}()
	go lan.receive(wire, link)
	return s
}

func (lan segment) receive(wire io.ReadWriter, link *channel.Endpoint) {
	for {
		frame := make([]byte, 2048)
		n, err := wire.Read(frame)
		if err != nil {
			log.Fatal(err)
		}
		if n < header.EthernetMinimumSize || n > 1514 {
			continue
		}
		frame = frame[:n]
		switch header.Ethernet(frame).Type() {
		case header.ARPProtocolNumber:
			// Don't answer address conflict detection probes for the guest itself.
			if n < 42 || !bytes.Equal(frame[38:42], lan.host.AsSlice()) {
				continue
			}
		case header.IPv4ProtocolNumber:
			ip := header.IPv4(frame[14:])
			if !ip.IsValid(len(ip)) || ip.HeaderLength() < 20 {
				continue
			}
			if ip.Protocol() == uint8(udp.ProtocolNumber) {
				payload := ip.Payload()
				if len(payload) < 8 {
					continue
				}
				u := header.UDP(payload)
				if u.SourcePort() == 68 && u.DestinationPort() == 67 {
					lan.replyDHCP(wire, u.Payload(), frame[6:12])
					continue
				}
				if lan.private || u.DestinationPort() != 53 || ip.DestinationAddress() != router {
					if !lan.private && ip.SourceAddress() == lan.client {
						emit("UDP", ip.DestinationAddress().String(), "blocked")
					}
					continue
				}
			} else if ip.Protocol() != uint8(tcp.ProtocolNumber) {
				continue
			}
			if ip.SourceAddress() != lan.client || ip.FragmentOffset() != 0 || ip.More() {
				continue
			}
		default:
			continue
		}
		pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(frame)})
		link.InjectInbound(0, pkt)
		pkt.DecRef()
	}
}

// The virtual link has exactly one guest. DHCP never leaves the Unix socket.
func (lan segment) replyDHCP(wire io.ReadWriter, data, mac []byte) {
	req, err := dhcpv4.FromBytes(data)
	if err != nil || !bytes.Equal(req.ClientHWAddr, mac) {
		return
	}
	var kind dhcpv4.MessageType
	switch req.MessageType() {
	case dhcpv4.MessageTypeDiscover:
		kind = dhcpv4.MessageTypeOffer
	case dhcpv4.MessageTypeRequest:
		kind = dhcpv4.MessageTypeAck
	default:
		return
	}
	server := net.IP(lan.host.AsSlice())
	reply, err := dhcpv4.NewReplyFromRequest(req, dhcpv4.WithMessageType(kind),
		dhcpv4.WithYourIP(net.IP(lan.client.AsSlice())), dhcpv4.WithServerIP(server),
		dhcpv4.WithOption(dhcpv4.OptServerIdentifier(server)), dhcpv4.WithNetmask(net.CIDRMask(24, 32)),
		dhcpv4.WithLeaseTime(3600))
	if err == nil && !lan.private {
		dhcpv4.WithRouter(server)(reply)
		dhcpv4.WithDNS(server)(reply)
	}
	if err != nil {
		return
	}
	data = reply.ToBytes()
	if len(data) > 1472 {
		return
	}
	frame := make([]byte, 42+len(data))
	header.Ethernet(frame).Encode(&header.EthernetFields{SrcAddr: routerMAC, DstAddr: header.EthernetBroadcastAddress, Type: header.IPv4ProtocolNumber})
	ip := header.IPv4(frame[14:])
	ip.Encode(&header.IPv4Fields{TotalLength: uint16(len(frame) - 14), TTL: 64, Protocol: uint8(udp.ProtocolNumber), SrcAddr: lan.host, DstAddr: header.IPv4Broadcast})
	ip.SetChecksum(^ip.CalculateChecksum())
	header.UDP(frame[34:]).Encode(&header.UDPFields{SrcPort: 67, DstPort: 68, Length: uint16(len(data) + 8)})
	copy(frame[42:], data)
	_, _ = wire.Write(frame)
}
