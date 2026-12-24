//go:build direct && !restricted && !link

package main

import (
	"log"
	"net/netip"
	"os"
)

func initPolicy() {
	if len(os.Args) != 2 || os.Args[1] != "direct" {
		log.Fatal("direct mode not requested")
	}
}

func allowed(_ netip.AddrPort) bool { return true }
