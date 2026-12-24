//go:build linux && arm64

// PID 1 of the disposable gateway. There is no shell, host mount or disk.
package main

import (
	"encoding/json"
	"io"
	"net"
	"os"
	"os/exec"
	"syscall"
	"time"

	"github.com/vishvananda/netlink"
	"golang.org/x/sys/unix"
)

type bootstrap struct {
	External string
	Inside   string
	Epoch    int64
	Domain   string
	Config   json.RawMessage
}

var console *os.File

func signal(code string) {
	if console != nil {
		_, _ = io.WriteString(console, "\nCAGE "+code+"\n")
	}
}

func halt(stage string) {
	signal("ERROR " + stage)
	time.Sleep(time.Second)
	_ = unix.Reboot(unix.LINUX_REBOOT_CMD_POWER_OFF)
	for {
		time.Sleep(time.Hour)
	}
}

func mount(fs, path string) {
	if unix.Mount(fs, path, fs, unix.MS_NOSUID|unix.MS_NOEXEC, "") != nil {
		halt("mount")
	}
}

func load(name string) bool {
	module, err := os.Open("/modules/" + name + ".ko")
	if err != nil {
		return false
	}
	defer module.Close()
	err = unix.FinitModule(int(module.Fd()), "", 0)
	return err == nil || err == unix.EEXIST
}

func openConsole() {
	for i := 0; i < 100; i++ {
		f, err := os.OpenFile("/dev/hvc0", os.O_RDWR|unix.O_NOCTTY, 0)
		if err == nil {
			console = f
			term, err := unix.IoctlGetTermios(int(f.Fd()), unix.TCGETS)
			if err != nil {
				halt("serial")
			}
			term.Iflag, term.Oflag, term.Lflag = 0, 0, 0
			term.Cc[unix.VMIN] = 1
			term.Cc[unix.VTIME] = 0
			if unix.IoctlSetTermios(int(f.Fd()), unix.TCSETS, term) != nil {
				halt("serial")
			}
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	halt("serial")
}

func configure(mac, address string, external bool) {
	for attempt := 0; attempt < 80; attempt++ {
		links, err := netlink.LinkList()
		if err != nil {
			halt("interfaces")
		}
		for _, link := range links {
			if link.Attrs().HardwareAddr.String() != mac {
				continue
			}
			addr, err := netlink.ParseAddr(address)
			if err != nil || netlink.AddrAdd(link, addr) != nil || netlink.LinkSetUp(link) != nil {
				halt("address")
			}
			if external {
				route := &netlink.Route{LinkIndex: link.Attrs().Index, Gw: net.IPv4(192, 168, 237, 1)}
				if netlink.RouteAdd(route) != nil {
					halt("route")
				}
			}
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	halt("interfaces")
}

func main() {
	if os.Getpid() != 1 {
		return
	}
	mount("devtmpfs", "/dev")
	mount("proc", "/proc")
	mount("sysfs", "/sys")
	openConsole()
	for _, name := range []string{"rng-core", "virtio-rng", "failover", "net_failover", "virtio_net"} {
		if !load(name) {
			halt("drivers")
		}
	}
	signal("BOOT")
	var cfg bootstrap
	decoder := json.NewDecoder(io.LimitReader(console, 65536))
	if decoder.Decode(&cfg) != nil || (cfg.Domain == "") == (len(cfg.Config) == 0) {
		halt("profile")
	}
	// A freshly booted VM may not have a real-time clock for TLS verification.
	if cfg.Epoch > 0 {
		_ = unix.Settimeofday(&unix.Timeval{Sec: cfg.Epoch})
	}
	lo, err := netlink.LinkByName("lo")
	if err != nil || netlink.LinkSetUp(lo) != nil {
		halt("loopback")
	}
	configure(cfg.External, "192.168.237.2/24", true)
	configure(cfg.Inside, "192.168.238.2/24", false)
	if cfg.Domain != "" {
		ip, ok := resolveServer(cfg.Domain)
		if !ok {
			halt("dns")
		}
		signal("RESOLVED " + ip.String())
		// The host first tears down the resolver-only uplink and pins a new
		// one to this IPv4 and the original port. No Xray process exists yet.
		var pinned struct{ Config json.RawMessage }
		if decoder.Decode(&pinned) != nil || len(pinned.Config) == 0 {
			halt("config")
		}
		cfg.Config = pinned.Config
	}
	if os.WriteFile("/run/xray.json", cfg.Config, 0400) != nil || os.Chown("/run/xray.json", 65534, 65534) != nil {
		halt("config")
	}
	cmd := exec.Command("/xray", "run", "-c", "/run/xray.json")
	cmd.Env = []string{"GOMAXPROCS=1", "GOMEMLIMIT=248MiB", "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"}
	cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: 65534, Gid: 65534}}
	if cmd.Start() != nil {
		halt("start")
	}
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	// Wait for the inbound listener on the isolated link, without dialing the internet.
	for i := 0; i < 100; i++ {
		select {
		case <-done:
			halt("xray")
		default:
		}
		c, err := net.DialTimeout("tcp4", "192.168.238.2:10808", 100*time.Millisecond)
		if err == nil {
			_ = c.Close()
			_ = os.Remove("/run/xray.json")
			signal("READY")
			<-done
			halt("xray")
		}
		time.Sleep(80 * time.Millisecond)
	}
	halt("listener")
}
