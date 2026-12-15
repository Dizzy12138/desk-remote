// Package deskmesh is the Desk Remote Android app's embedded mesh node.
//
// It runs a tsnet node (tailscale.com v1.106.4, built from the same pinned
// source and the same direct-only patch as the desktop tailscaled, see
// scripts/build-android-network.sh) whose packets flow through the TUN of
// the app's VpnService. Other apps on the phone (Moonlight) reach the hosts'
// 100.x addresses through the routes of that VPN.
//
// The API is shaped for gomobile bind: plain strings, ints and small structs.
// Kotlin implements Platform on top of android.net.VpnService.
package deskmesh

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/tailscale/wireguard-go/tun"
	_ "golang.org/x/mobile/bind" // keeps the gomobile runtime in go.mod
	"golang.org/x/sys/unix"
	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tstun"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/version"
)

// Platform is implemented by the app's VpnService.
type Platform interface {
	// Protect excludes a socket of this node from the VPN
	// (VpnService.protect), so control and peer traffic use the physical
	// network.
	Protect(fd int32) bool
	// Establish builds the VPN interface with the node's addresses and the
	// mesh routes (both space-separated CIDRs) and returns the detached TUN
	// file descriptor. It is called again whenever the node's addresses
	// change or Reconfigure is called; the previous descriptor is closed by
	// this package.
	Establish(addresses, routes string, mtu int32) (int32, error)
	// Interfaces lists the network interfaces (see parseInterfaces).
	Interfaces() string
	// Log receives one log line of the node.
	Log(line string)
}

// Status is the node state the app polls.
type Status struct {
	// State is the ipn.State name: NoState, NeedsLogin, NeedsMachineAuth,
	// Stopped, Starting or Running. "Off" when no node runs.
	State string
	// Address and Address6 are the node's mesh IPv4 (100.x) and IPv6
	// addresses, empty until assigned.
	Address  string
	Address6 string
	// Tags are the node's ACL tags, comma-separated.
	Tags string
	// Tunnel reports whether the VPN interface is established.
	Tunnel bool
	// Error is the last start, login or VPN error, empty when none.
	Error string
}

// Only the mesh ranges go through the VPN: the CGNAT range of node IPv4
// addresses and Tailscale's IPv6 ULA range. No default route, no DNS.
const (
	meshRoute4 = "100.64.0.0/10"
	meshRoute6 = "fd7a:115c:a1e0::/48"
)

// pilotCA optionally holds a base64 PEM CA for a private control server.
// Set at build time from DESK_NETWORK_CA, like the desktop daemon's
// deskRemotePilotCA. It is added to the system roots of this process.
var pilotCA string

var defaultMTU = int(tstun.DefaultTUNMTU())

var (
	mu  sync.Mutex
	cur *node
)

type node struct {
	srv      *tsnet.Server
	lc       *local.Client
	devices  *multiTUN
	platform Platform
	prefs    *ipn.Prefs
	cancel   context.CancelFunc
	done     chan struct{}
	kick     chan struct{}

	stateMu sync.Mutex
	tun4    netip.Addr
	tun6    netip.Addr
	tunnel  bool
	lastErr string
}

// Version is the embedded tailscale version stamp. Direct-only builds end
// in "-deskremote-direct-only".
func Version() string { return version.Long() }

// Start starts the node with its state in stateDir (app-private storage).
// controlURL is the login server; authKey may be empty when the state
// already holds a node, otherwise it is a one-time pre-auth key. Start
// returns once the node runs; poll CurrentStatus for NeedsLogin or Running.
func Start(stateDir, hostname, controlURL, authKey string, platform Platform) error {
	if platform == nil {
		return errors.New("deskmesh: no platform")
	}
	control, err := url.Parse(controlURL)
	if err != nil || control.Scheme != "https" || control.Host == "" {
		return fmt.Errorf("deskmesh: login server must be an https URL")
	}
	if !filepath.IsAbs(stateDir) {
		return errors.New("deskmesh: state directory must be absolute")
	}
	mu.Lock()
	defer mu.Unlock()
	if cur != nil {
		return errors.New("deskmesh: already running")
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return err
	}
	setupProcess(stateDir, platform)

	logf := func(format string, args ...any) { platform.Log(fmt.Sprintf(format, args...)) }
	netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) { return parseInterfaces(platform.Interfaces()) })
	setProtect(platform)

	devices := newTUNDevices()
	srv := &tsnet.Server{
		Dir:        stateDir,
		Hostname:   hostname,
		ControlURL: controlURL,
		AuthKey:    authKey,
		Tun:        devices,
		Logf:       logf,
		UserLogf:   logf,
	}
	if err := srv.Start(); err != nil {
		srv.Close()
		setProtect(nil)
		return fmt.Errorf("deskmesh: start: %w", err)
	}
	lc, err := srv.LocalClient()
	if err != nil {
		srv.Close()
		setProtect(nil)
		return fmt.Errorf("deskmesh: local client: %w", err)
	}
	prefs := ipn.NewPrefs()
	prefs.Hostname = hostname
	prefs.WantRunning = true
	prefs.ControlURL = controlURL
	ctx, cancel := context.WithCancel(context.Background())
	n := &node{
		srv: srv, lc: lc, devices: devices, platform: platform, prefs: prefs,
		cancel: cancel, done: make(chan struct{}), kick: make(chan struct{}, 1),
	}
	go n.track(ctx)
	cur = n
	return nil
}

// Login enrolls the node with a one-time pre-auth key, as `tailscale up
// --auth-key` does. Use it when CurrentStatus reports NeedsLogin. With an
// empty key it only re-applies the preferences (WantRunning), for Stopped.
func Login(authKey string) error {
	n := running()
	if n == nil {
		return errors.New("deskmesh: not running")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	// Same sequence as tsnet.Server.Start with an AuthKey.
	if err := n.lc.Start(ctx, ipn.Options{UpdatePrefs: n.prefs, AuthKey: authKey}); err != nil {
		n.setError(err)
		return err
	}
	st, err := n.lc.StatusWithoutPeers(ctx)
	if authKey != "" && err == nil && st.BackendState == ipn.NeedsLogin.String() {
		if err := n.lc.StartLoginInteractive(ctx); err != nil {
			n.setError(err)
			return err
		}
	}
	return nil
}

// CurrentStatus reports the node state. It never returns nil.
func CurrentStatus() *Status {
	n := running()
	if n == nil {
		return &Status{State: "Off"}
	}
	out := &Status{}
	n.stateMu.Lock()
	out.Tunnel = n.tunnel
	out.Error = n.lastErr
	n.stateMu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	st, err := n.lc.StatusWithoutPeers(ctx)
	if err != nil {
		out.State = "NoState"
		if out.Error == "" {
			out.Error = err.Error()
		}
		return out
	}
	out.State = st.BackendState
	for _, ip := range st.TailscaleIPs {
		if ip.Is4() && out.Address == "" {
			out.Address = ip.String()
		} else if ip.Is6() && out.Address6 == "" {
			out.Address6 = ip.String()
		}
	}
	if st.Self != nil && st.Self.Tags != nil {
		out.Tags = strings.Join(st.Self.Tags.AsSlice(), ",")
	}
	return out
}

// Ping sends a disco ping to peer (a mesh IP) and reports whether the pong
// came back over a direct UDP path; the equivalent of `tailscale ping`.
func Ping(peer string, timeoutMillis int32) *PingResult {
	target, err := netip.ParseAddr(strings.TrimSpace(peer))
	if err != nil {
		return &PingResult{LatencyMillis: -1, Error: "invalid address"}
	}
	n := running()
	if n == nil {
		return &PingResult{LatencyMillis: -1, Error: "mesh is not running"}
	}
	if timeoutMillis < 500 {
		timeoutMillis = 500
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMillis)*time.Millisecond)
	defer cancel()
	result, err := n.lc.Ping(ctx, target, tailcfg.PingDisco)
	return classify(target, result, err)
}

// Reconfigure re-establishes the VPN interface with the current addresses,
// e.g. after Moonlight was installed and must be added to the VPN's apps.
func Reconfigure() error {
	n := running()
	if n == nil {
		return errors.New("deskmesh: not running")
	}
	n.stateMu.Lock()
	n.tun4, n.tun6 = netip.Addr{}, netip.Addr{}
	n.stateMu.Unlock()
	select {
	case n.kick <- struct{}{}:
	default:
	}
	return nil
}

// NetworkChanged tells the node that the phone's default (non-VPN) network
// changed: ifname is its interface name ("" when offline), gateway its IPv4
// gateway or "". Android has no netlink monitor for apps, so without this the
// node would notice a Wi-Fi/mobile switch only after its 10-minute poll.
func NetworkChanged(ifname, gateway string) {
	updateDefaultRoute(ifname, gateway)
	n := running()
	if n == nil {
		return
	}
	if sys := n.srv.Sys(); sys != nil {
		if mon, ok := sys.NetMon.GetOK(); ok && mon != nil {
			mon.InjectEvent()
		}
	}
}

// Stop stops the node and closes the VPN interface. The state stays in the
// state directory, so the next Start needs no key.
func Stop() {
	mu.Lock()
	n := cur
	cur = nil
	mu.Unlock()
	if n == nil {
		return
	}
	n.cancel()
	<-n.done
	n.srv.Close()
	setProtect(nil)
	netmon.RegisterInterfaceGetter(nil)
}

func running() *node {
	mu.Lock()
	defer mu.Unlock()
	return cur
}

func (n *node) setError(err error) {
	n.stateMu.Lock()
	defer n.stateMu.Unlock()
	if err == nil {
		n.lastErr = ""
	} else {
		n.lastErr = err.Error()
	}
}

// track (re)establishes the VPN whenever the node's addresses change.
func (n *node) track(ctx context.Context) {
	defer close(n.done)
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		ip4, ip6 := n.srv.TailscaleIPs()
		n.stateMu.Lock()
		changed := ip4.IsValid() && (ip4 != n.tun4 || ip6 != n.tun6)
		n.stateMu.Unlock()
		if changed {
			n.establish(ip4, ip6)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-n.kick:
		}
	}
}

func (n *node) establish(ip4, ip6 netip.Addr) {
	addresses := []string{netip.PrefixFrom(ip4, 32).String()}
	routes := []string{meshRoute4}
	if ip6.IsValid() {
		addresses = append(addresses, netip.PrefixFrom(ip6, 128).String())
		routes = append(routes, meshRoute6)
	}
	fd, err := n.platform.Establish(strings.Join(addresses, " "), strings.Join(routes, " "), int32(defaultMTU))
	if err != nil {
		n.setError(fmt.Errorf("VPN: %w", err))
		return
	}
	dev, _, err := tun.CreateUnmonitoredTUNFromFD(int(fd))
	if err != nil {
		unix.Close(int(fd))
		n.setError(fmt.Errorf("TUN: %w", err))
		return
	}
	n.devices.add(dev)
	n.devices.Up()
	n.stateMu.Lock()
	n.tun4, n.tun6, n.tunnel, n.lastErr = ip4, ip6, true, ""
	n.stateMu.Unlock()
	n.platform.Log(fmt.Sprintf("deskmesh: VPN established for %v", addresses))
}

var processOnce sync.Once

// setupProcess prepares process-wide settings once: Go's log output, the
// directories os.UserCacheDir/UserConfigDir resolve to, and the pilot CA.
func setupProcess(stateDir string, platform Platform) {
	log.SetFlags(0)
	log.SetOutput(platformWriter{platform})
	processOnce.Do(func() {
		base := filepath.Dir(stateDir)
		for key, dir := range map[string]string{"HOME": base, "XDG_CACHE_HOME": filepath.Join(base, "cache"),
			"XDG_CONFIG_HOME": filepath.Join(base, "config")} {
			if _, ok := os.LookupEnv(key); !ok {
				os.Setenv(key, dir)
			}
		}
		if pilotCA == "" {
			return
		}
		pem, err := base64.StdEncoding.DecodeString(pilotCA)
		path := filepath.Join(base, "deskremote-pilot-ca.pem")
		if err == nil {
			err = os.WriteFile(path, pem, 0o600)
		}
		if err != nil {
			platform.Log("deskmesh: pilot CA unusable: " + err.Error())
			return
		}
		// Go then reads this file plus the system (and user) CA directories
		// of Android; only Go code of this process is affected.
		os.Setenv("SSL_CERT_FILE", path)
	})
}

type platformWriter struct{ p Platform }

func (w platformWriter) Write(b []byte) (int, error) {
	w.p.Log(strings.TrimRight(string(b), "\n"))
	return len(b), nil
}

var _ io.Writer = platformWriter{}
