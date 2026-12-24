//go:build restricted && !direct && !link

package main

import (
	"log"
	"net/netip"
	"os"

	"app-cage/gateway/internal/policy"
)

// No option in this executable permits an unrestricted uplink.
var permitted netip.AddrPort

func initPolicy() {
	if len(os.Args) != 3 {
		log.Fatal("expected exactly one VPN endpoint")
	}
	adapter = os.Args[1]
	addr, err := netip.ParseAddrPort(os.Args[2])
	if err != nil || !policy.Public(addr.Addr()) || addr.Port() == 0 {
		log.Fatal("invalid destination")
	}
	permitted = addr
}

func allowed(target netip.AddrPort) bool { return target == permitted }
