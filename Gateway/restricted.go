//go:build restricted && !link

package main

import (
	"log"
	"net/netip"
	"os"
	"strconv"
	"strings"

	"app-cage/gateway/internal/policy"
)

// No option in this executable permits an unrestricted uplink.
var permitted netip.AddrPort

func initPolicy() {
	if len(os.Args) != 3 {
		log.Fatal("expected an interface and exactly one VPN endpoint")
	}
	adapter = os.Args[1]
	suffix, ok := strings.CutPrefix(adapter, "en")
	if _, err := strconv.ParseUint(suffix, 10, 32); !ok || err != nil {
		log.Fatal("expected a Wi-Fi or Ethernet interface")
	}
	addr, err := netip.ParseAddrPort(os.Args[2])
	if err != nil || !policy.Public(addr.Addr()) || addr.Port() == 0 {
		log.Fatal("invalid destination")
	}
	permitted = addr
}

func allowed(target netip.AddrPort) bool { return target == permitted }
