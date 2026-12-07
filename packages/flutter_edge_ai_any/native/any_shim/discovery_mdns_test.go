//go:build anymdns

package main

// Host tests of the Android discovery backend (go test -tags anymdns):
// the getifaddrs table, the probe and the silence warning run on Linux and
// macOS as on Android.

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"
	"go.uber.org/zap"

	"anyshim/mdns"
)

// requireLAN: ANY_REQUIRE_LAN=1 (CI, on the targets where LAN must work)
// turns a host without a usable interface into a failure.
func requireLAN() bool { return os.Getenv("ANY_REQUIRE_LAN") != "" }

// usableOnHost returns the usable interfaces of this host's table, and
// skips the test without one (or on a table error), or fails it when
// requireLAN.
func usableOnHost(t *testing.T, table []mdns.Iface, err error) []mdns.Iface {
	t.Helper()
	var msg string
	switch {
	case err != nil:
		msg = fmt.Sprintf("interface table: %v", err)
	case len(mdns.Usable(table)) == 0:
		msg = "no usable interface on this host"
	default:
		return mdns.Usable(table)
	}
	if requireLAN() {
		t.Fatal(msg + " (ANY_REQUIRE_LAN is set)")
	}
	t.Skip(msg)
	return nil
}

func TestReadIfTableOnHost(t *testing.T) {
	table, err := readIfTable()
	if err != nil {
		t.Fatal(err)
	}
	var lo bool
	for _, f := range table {
		if f.Loopback {
			lo = true
			if f.Usable() {
				t.Fatalf("loopback usable: %+v", f)
			}
			// The netmask is read: 127.0.0.1/8 holds 127.0.0.2.
			if f.Index == 0 || len(f.IPv4) == 0 || !f.OnLink(net.IPv4(127, 0, 0, 2)) {
				t.Fatalf("loopback row %+v", f)
			}
		}
	}
	if !lo {
		t.Fatalf("no loopback in %+v", table)
	}
	usable := usableOnHost(t, table, nil)
	for _, f := range usable {
		if len(f.Subnets) != len(f.IPv4) {
			t.Fatalf("subnets %+v", f)
		}
	}
	t.Logf("usable: %+v", usable)
}

func TestMDNSProbeOnHost(t *testing.T) {
	for v, p := range map[mdns.Verdict]sdkp2p.Possibility{
		mdns.Possible:     sdkp2p.PossibilityPossible,
		mdns.NoInterfaces: sdkp2p.PossibilityNoInterfaces,
		mdns.Restricted:   sdkp2p.PossibilityRestricted,
		mdns.Unknown:      sdkp2p.PossibilityUnknown,
	} {
		if possibilityOf(v) != p {
			t.Fatalf("%v → %v", v, possibilityOf(v))
		}
	}
	table, err := readIfTable()
	if err != nil {
		t.Fatalf("interface table: %v", err)
	}
	want := sdkp2p.PossibilityPossible
	if len(mdns.Usable(table)) == 0 {
		if requireLAN() {
			t.Fatal("no usable interface on this host (ANY_REQUIRE_LAN is set)")
		}
		want = sdkp2p.PossibilityNoInterfaces
	}
	// One probe: its verdict and its own error decide together (driverError
	// is process-wide; a second probe could fail otherwise). mdnsProbe's
	// recording of the error is held by the fake-IO tests below.
	v, perr := mdns.Probe(mdnsIO.table, mdnsIO.group, mdnsIO.ephemeral)
	if got := possibilityOf(v); got != want {
		e := fmt.Sprint(perr)
		if multicastBlockedOnCI(want, got, e) {
			t.Skipf("probe %v (%s): multicast does not work on this CI runner; skipped unless ANY_REQUIRE_LAN is set", got, e)
		}
		t.Fatalf("probe %v (%s), want %v", got, e, want)
	}
}

// multicastBlockedOnCI is a probe that found a usable interface but could
// join or send on none, on a CI runner that does not require LAN (a VM's
// en0 with no multicast): skipped there, as requireLANPeer does. Anywhere
// else, or for any other failure (a socket that does not open), it fails.
func multicastBlockedOnCI(want, got sdkp2p.Possibility, probeErr string) bool {
	return os.Getenv("CI") != "" && !requireLAN() &&
		want == sdkp2p.PossibilityPossible && got == sdkp2p.PossibilityUnknown &&
		(strings.Contains(probeErr, "join ") || strings.Contains(probeErr, "send on "))
}

// The skip of TestMDNSProbeOnHost is narrow: only on CI without
// ANY_REQUIRE_LAN, only for a multicast join or send failure.
func TestMulticastBlockedOnCIIsNarrow(t *testing.T) {
	// mdns.Probe's own error: its per-interface failures, joined (probe.go).
	const blocked = "join en0 (#7): setsockopt: no such device; send on en0 (#7): sendto: network is unreachable"
	u, p := sdkp2p.PossibilityUnknown, sdkp2p.PossibilityPossible
	t.Setenv("ANY_REQUIRE_LAN", "")
	t.Setenv("CI", "")
	if multicastBlockedOnCI(p, u, blocked) {
		t.Fatal("skipped off CI")
	}
	t.Setenv("CI", "true")
	if !multicastBlockedOnCI(p, u, blocked) {
		t.Fatal("not skipped on CI for a blocked join/send")
	}
	if multicastBlockedOnCI(p, u, "mdns probe: listen udp4 0.0.0.0:5353: socket: too many open files") {
		t.Fatal("skipped a socket that did not open")
	}
	if multicastBlockedOnCI(p, sdkp2p.PossibilityRestricted, blocked) {
		t.Fatal("skipped a restricted probe")
	}
	t.Setenv("ANY_REQUIRE_LAN", "1")
	if multicastBlockedOnCI(p, u, blocked) {
		t.Fatal("skipped with ANY_REQUIRE_LAN set")
	}
}

// A session that hears nothing from another device for rxSilenceAfter says
// multicast does not reach this device; the warning goes once a packet
// from another device arrives, when a session starts, and when the last
// session ends.
func TestRxSilenceWarning(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	var mu sync.Mutex
	var rx int64
	oldCount, oldAfter := rxCount, rxSilenceAfter
	rxCount = func() int64 { mu.Lock(); defer mu.Unlock(); return rx }
	rxSilenceAfter = 30 * time.Millisecond
	t.Cleanup(func() { rxCount, rxSilenceAfter = oldCount, oldAfter })
	bump := func() { mu.Lock(); rx++; mu.Unlock() }
	warned := func() bool { _, ok := mdnsDiscoveryInfo()["multicastWarning"]; return ok }

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rxSessionBegin()
	watchRxSilence(ctx)
	if l, ok := mdnsDiscoveryInfo()["multicastLock"].(string); !ok || l == "" {
		t.Fatalf("info has no multicastLock: %v", mdnsDiscoveryInfo())
	}
	if w := mdnsDiscoveryInfo()["multicastWarning"]; w != multicastSilenceWarning {
		t.Fatalf("no warning after a silent session: %v", mdnsDiscoveryInfo())
	}
	bump()
	if warned() {
		t.Fatal("warning kept after a packet from another device")
	}
	// A session that hears something raises nothing.
	rxSessionEnd()
	rxSessionBegin()
	go func() { time.Sleep(5 * time.Millisecond); bump() }()
	watchRxSilence(ctx)
	if warned() {
		t.Fatal("warning raised although a packet arrived")
	}
	// Raised again; a new session (another account) starts afresh.
	watchRxSilence(ctx)
	if !warned() {
		t.Fatal("no warning")
	}
	rxSessionBegin()
	if warned() {
		t.Fatal("warning kept into a new session")
	}
	watchRxSilence(ctx)
	if !warned() {
		t.Fatal("no warning")
	}
	// The last session ends: nothing runs, nothing to warn about.
	rxSessionEnd()
	if !warned() {
		t.Fatal("warning dropped while a session still runs")
	}
	rxSessionEnd()
	if warned() {
		t.Fatal("warning kept after the last session ended")
	}
	// A watcher whose session has ended by the time its timer fires (the
	// session's end and its context's cancel are not one step) raises
	// nothing.
	watchRxSilence(ctx)
	if warned() {
		t.Fatal("raised with no session running")
	}

	// Browsing only (port 5353 held): the browser hears only the unicast
	// answers to its own queries, so silence says nothing about multicast,
	// and what it hears says nothing either; no warning is raised. Back
	// on port 5353, the watch starts a full window afresh.
	only := int64(1)
	oldOnly, oldRecheck := browseOnlyCount, rxBrowseOnlyRecheck
	browseOnlyCount = func() int64 { mu.Lock(); defer mu.Unlock(); return only }
	rxBrowseOnlyRecheck = 5 * time.Millisecond
	t.Cleanup(func() { browseOnlyCount, rxBrowseOnlyRecheck = oldOnly, oldRecheck })
	rxSessionBegin()
	defer rxSessionEnd()
	watched := make(chan struct{})
	go func() { watchRxSilence(ctx); close(watched) }()
	time.Sleep(2 * rxSilenceAfter)
	bump() // a unicast answer from another device
	time.Sleep(2 * rxSilenceAfter)
	if warned() {
		t.Fatal("raised while browsing only")
	}
	select {
	case <-watched:
		t.Fatal("the watch ended while browsing only: nothing would watch the session back on port 5353")
	default:
	}
	mu.Lock()
	only = 0
	mu.Unlock()
	back := time.Now()
	waitInfo(t, "the warning after the move back to port 5353", warned)
	if d := time.Since(back); d < rxSilenceAfter {
		t.Fatalf("raised %v after the move back, before a full window of %v", d, rxSilenceAfter)
	}
	<-watched
	mu.Lock()
	only = 1
	mu.Unlock()
	if warned() {
		t.Fatal("warning shown while browsing only")
	}
}

// okConn is a socket that accepts every option and send and reads nothing;
// joinErr, when set, fails the join on one interface index.
type okConn struct {
	closed  chan struct{}
	once    sync.Once
	joinErr map[int]error
}

func newOKConn() *okConn { return &okConn{closed: make(chan struct{})} }

func (c *okConn) ReadFrom([]byte) (int, int, *net.UDPAddr, error) {
	<-c.closed
	return 0, 0, nil, net.ErrClosed
}
func (c *okConn) WriteTo([]byte, mdns.Iface, *net.UDPAddr) error { return nil }
func (c *okConn) JoinGroup(f mdns.Iface) error                   { return c.joinErr[f.Index] }
func (c *okConn) LeaveGroup(mdns.Iface) error                    { return nil }
func (c *okConn) Close() error                                   { c.once.Do(func() { close(c.closed) }); return nil }

func okOpener() (mdns.PacketConn, error) { return newOKConn(), nil }

func usableTable() ([]mdns.Iface, error) {
	return mdns.MergeTable([]mdns.Row{
		{Name: "wlan0", Index: 3, Up: true, Multicast: true, IPv4: net.ParseIP("192.168.1.10"), Mask: net.CIDRMask(24, 32)},
		{Name: "eth0", Index: 4, Up: true, Multicast: true, IPv4: net.ParseIP("10.0.0.10"), Mask: net.CIDRMask(24, 32)},
	}), nil
}

// swapMDNSIO points the driver and the probe at a fake table and sockets,
// and clears the process-wide state before and after.
func swapMDNSIO(t *testing.T, table func() ([]mdns.Iface, error), group, eph mdns.Opener) {
	t.Helper()
	old := mdnsIO
	mdnsIO.table, mdnsIO.group, mdnsIO.ephemeral = table, group, eph
	reset := func() {
		mdnsState.Lock()
		mdnsState.driverError, mdnsState.responder, mdnsState.respOff = "", "", 0
		mdnsState.probeLogged = ""
		mdnsState.Unlock()
	}
	reset()
	t.Cleanup(func() { mdnsIO = old; reset() })
}

// clearMDNSError empties driverError (a test's reset between steps).
func clearMDNSError() {
	mdnsState.Lock()
	mdnsState.driverError = ""
	mdnsState.Unlock()
}

// A clean probe clears driverError only when no error was written while
// it ran: one written meanwhile (another account's session) stays.
func TestMDNSProbeKeepsErrorWrittenWhileItRan(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	noteMDNSError(errors.New("before the probe"))
	mdnsIO.table = func() ([]mdns.Iface, error) {
		noteMDNSError(errors.New("mdns browse: written while the probe ran"))
		return usableTable()
	}
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); e != "mdns browse: written while the probe ran" {
		t.Fatalf("a clean probe erased the error written while it ran: driverError %q", e)
	}
	mdnsIO.table = usableTable
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); e != "" {
		t.Fatalf("a clean probe with no write meanwhile kept driverError %q", e)
	}
}

// A probe that finds no usable interface is nointerfaces with an error,
// which overwrites driverError: only a probe that says possible is clean
// (as on Apple platforms).
func TestMDNSProbeNoInterfacesNoted(t *testing.T) {
	noneTable := func() ([]mdns.Iface, error) {
		return mdns.MergeTable([]mdns.Row{{Name: "lo", Index: 1, Up: true, Loopback: true, IPv4: net.ParseIP("127.0.0.1"), Mask: net.CIDRMask(8, 32)}}), nil
	}
	swapMDNSIO(t, noneTable, okOpener, okOpener)
	noteMDNSError(errors.New("mdns browse: before"))
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityNoInterfaces {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); e != "mdns probe (nointerfaces): "+mdns.ErrNoInterfaces.Error() {
		t.Fatalf("driverError %q after a nointerfaces probe", e)
	}
}

// probeLines records the probe's log lines for the test.
func probeLines(t *testing.T) func() []string {
	t.Helper()
	var mu sync.Mutex
	var lines []string
	old := probeWarn
	probeWarn = func(line string, _ ...zap.Field) {
		mu.Lock()
		lines = append(lines, line)
		mu.Unlock()
	}
	t.Cleanup(func() { probeWarn = old })
	return func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), lines...)
	}
}

// A probe that passes on one interface and fails on another is possible:
// discovery runs, so the failure is only logged (once per text) and the
// probe is clean, clearing driverError.
func TestMDNSProbeOneInterfaceFailingIsClean(t *testing.T) {
	oneFails := func() (mdns.PacketConn, error) {
		c := newOKConn()
		c.joinErr = map[int]error{4: os.NewSyscallError("setsockopt", syscall.ENODEV)}
		return c, nil
	}
	swapMDNSIO(t, usableTable, oneFails, okOpener)
	lines := probeLines(t)
	noteMDNSError(errors.New("mdns browse: before"))
	for range 3 {
		if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
			t.Fatalf("probe %v", p)
		}
		if e := driverError(); e != "" {
			t.Fatalf("driverError %q after a probe that passed on one interface", e)
		}
	}
	want := "mdns probe: possible; failed on another interface: join eth0 (#4): setsockopt: " + syscall.ENODEV.Error()
	if l := lines(); len(l) != 1 || l[0] != want {
		t.Fatalf("log lines %q, want one %q", l, want)
	}
	mdnsIO.group = okOpener
	mdnsProbe(context.Background(), 0)
	mdnsIO.group = oneFails
	mdnsProbe(context.Background(), 0)
	if l := lines(); len(l) != 2 || l[1] != want {
		t.Fatalf("log lines %q: the failure back after a clean probe is logged again", l)
	}
}

// The probe's log line is written once per verdict and text: a probe the
// SDK repeats while the same failure lasts logs it once, while driverError
// is written by every one of them.
func TestMDNSProbeLogDeduped(t *testing.T) {
	tableErr := func() ([]mdns.Iface, error) { return nil, errors.New("getifaddrs: B") }
	swapMDNSIO(t, tableErr, okOpener, okOpener)
	lines := probeLines(t)
	for range 3 {
		mdnsProbe(context.Background(), 0)
		if e := driverError(); e != "mdns probe (unknown): getifaddrs: B" {
			t.Fatalf("driverError %q", e)
		}
		noteMDNSError(errors.New("mdns browse: between"))
	}
	if l := lines(); len(l) != 1 || l[0] != "mdns probe: unknown (getifaddrs: B)" {
		t.Fatalf("log lines %q, want one", l)
	}
	mdnsIO.table = func() ([]mdns.Iface, error) { return nil, fmt.Errorf("getifaddrs: %w", syscall.EACCES) }
	mdnsProbe(context.Background(), 0)
	mdnsProbe(context.Background(), 0)
	mdnsIO.table = tableErr
	mdnsProbe(context.Background(), 0)
	want := []string{
		"mdns probe: unknown (getifaddrs: B)",
		"mdns probe: restricted (getifaddrs: " + syscall.EACCES.Error() + ")",
		"mdns probe: unknown (getifaddrs: B)",
	}
	if l := lines(); fmt.Sprint(l) != fmt.Sprint(want) {
		t.Fatalf("log lines %q, want %q", l, want)
	}
}

func driverError() string {
	e, _ := mdnsDiscoveryInfo()["driverError"].(string)
	return e
}

func waitInfo(t *testing.T, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s: %v", what, mdnsDiscoveryInfo())
		}
		time.Sleep(2 * time.Millisecond)
	}
}

// info().p2p.driverError holds the most recent discovery error that stops
// discovery since the last probe that said possible, process-wide: a
// failed probe, a session that ends with an error; not a join that fails
// on one interface while another runs. A probe that says possible (the
// SDK probes before every session) clears it.
func TestMDNSDriverErrorInInfo(t *testing.T) {
	tableErr := func() ([]mdns.Iface, error) { return nil, errors.New("getifaddrs: no buffer space") }
	swapMDNSIO(t, tableErr, okOpener, okOpener)
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityUnknown {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); !strings.Contains(e, "mdns probe (unknown): getifaddrs: no buffer space") {
		t.Fatalf("driverError %q", e)
	}
	mdnsIO.table = usableTable
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); e != "" {
		t.Fatalf("driverError %q after a clean probe", e)
	}

	// A session that ends with an error.
	mdnsIO.table = tableErr
	d := newMDNSDriver()
	if err := d.Browse(context.Background(), "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {}); err == nil {
		t.Fatal("browse without a table")
	}
	if e := driverError(); !strings.HasPrefix(e, "mdns browse: interface table: getifaddrs") {
		t.Fatalf("driverError %q", e)
	}
	clearMDNSError()
	if err := d.Announce(context.Background(), sdkp2p.Announcement{PeerId: "p", ServiceType: "_any._tcp", Port: 1}); err == nil {
		t.Fatal("announce without a table")
	}
	if e := driverError(); !strings.HasPrefix(e, "mdns announce: interface table") {
		t.Fatalf("driverError %q", e)
	}

	// A join that fails on one of two interfaces: the session runs on the
	// other, so it is only logged; driverError is for what stops
	// discovery.
	clearMDNSError()
	mdnsIO.table = usableTable
	mdnsIO.group = func() (mdns.PacketConn, error) {
		c := newOKConn()
		c.joinErr = map[int]error{4: os.NewSyscallError("setsockopt", syscall.ENODEV)}
		return c, nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- newMDNSDriver().Browse(ctx, "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	}()
	time.Sleep(50 * time.Millisecond)
	if e := driverError(); e != "" {
		t.Fatalf("driverError %q for one interface's join while another runs", e)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("browse ended with %v", err)
	}
}

// Port 5353 held by another responder: the session goes on browse-only,
// info().p2p.responder says the responder is off and why while any
// Announce runs without one, and is cleared when the last such Announce
// ends or a later one gets the port.
func TestMDNSResponderOffInInfo(t *testing.T) {
	inUse := &net.OpError{Op: "listen", Net: "udp4", Err: os.NewSyscallError("bind", syscall.EADDRINUSE)}
	swapMDNSIO(t, usableTable, func() (mdns.PacketConn, error) { return nil, inUse }, okOpener)
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v with 5353 held", p)
	}
	d := newMDNSDriver()
	ctx, cancel := context.WithCancel(context.Background())
	ann, br := make(chan error, 1), make(chan error, 1)
	go func() {
		ann <- d.Announce(ctx, sdkp2p.Announcement{PeerId: "p", ServiceType: "_any._tcp", Port: 1})
	}()
	go func() { br <- d.Browse(ctx, "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {}) }()
	want := mdns.ErrPortHeld.Error() + "; browsing only"
	waitInfo(t, "responder off", func() bool { return mdnsDiscoveryInfo()["responder"] == want })
	time.Sleep(50 * time.Millisecond)
	select {
	case err := <-ann:
		t.Fatalf("announce ended: %v", err)
	case err := <-br:
		t.Fatalf("browse ended: %v", err)
	default:
	}
	if e := driverError(); e != "" {
		t.Fatalf("driverError %q", e)
	}
	// A second account's Announce off too: the field stays while either
	// runs, and goes when both have ended.
	ctx2, cancel2 := context.WithCancel(context.Background())
	ann2 := make(chan error, 1)
	go func() {
		ann2 <- newMDNSDriver().Announce(ctx2, sdkp2p.Announcement{PeerId: "q", ServiceType: "_any._tcp", Port: 2})
	}()
	waitInfo(t, "second responder off", func() bool { mdnsState.Lock(); defer mdnsState.Unlock(); return mdnsState.respOff == 2 })
	cancel()
	if err := <-ann; err != nil {
		t.Fatal(err)
	}
	if err := <-br; err != nil {
		t.Fatal(err)
	}
	if r := mdnsDiscoveryInfo()["responder"]; r != want {
		t.Fatalf("responder %v while the second Announce is still off", r)
	}
	cancel2()
	if err := <-ann2; err != nil {
		t.Fatal(err)
	}
	if r, ok := mdnsDiscoveryInfo()["responder"]; ok {
		t.Fatalf("responder %v after every Announce ended", r)
	}
	mdnsIO.group = okOpener
	d = newMDNSDriver() // a driver reads mdnsIO when it is made
	ctx, cancel = context.WithCancel(context.Background())
	defer cancel()
	go func() { ann <- d.Announce(ctx, sdkp2p.Announcement{PeerId: "p", ServiceType: "_any._tcp", Port: 1}) }()
	waitInfo(t, "responder back", func() bool { _, ok := mdnsDiscoveryInfo()["responder"]; return !ok })
}

// A driver mdns.New refused ends every session with its error, recorded
// in driverError and logged as any session's.
func TestFailedDriverReportsError(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	f := failedDriver{errors.New("mdns: Timing.Tick is negative (-1ns)")}
	if err := f.Browse(context.Background(), "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {}); err == nil {
		t.Fatal("browse")
	}
	if e := driverError(); e != "mdns browse: mdns: Timing.Tick is negative (-1ns)" {
		t.Fatalf("driverError %q", e)
	}
	clearMDNSError()
	if err := f.Announce(context.Background(), sdkp2p.Announcement{PeerId: "p", ServiceType: "_any._tcp", Port: 1}); err == nil {
		t.Fatal("announce")
	}
	if e := driverError(); e != "mdns announce: mdns: Timing.Tick is negative (-1ns)" {
		t.Fatalf("driverError %q", e)
	}
}

// The model of driverError: every error overwrites it, whatever it held
// (a recurring error after another one shows again: no dedupe of the
// field), and a probe that says possible clears it, whatever it held.
func TestMDNSDriverErrorModel(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	a := failedDriver{errors.New("A")}
	tableErr := func() ([]mdns.Iface, error) { return nil, errors.New("getifaddrs: B") }
	a.Browse(context.Background(), "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	if e := driverError(); e != "mdns browse: A" {
		t.Fatalf("driverError %q", e)
	}
	mdnsIO.table = tableErr
	mdnsProbe(context.Background(), 0)
	if e := driverError(); e != "mdns probe (unknown): getifaddrs: B" {
		t.Fatalf("driverError %q after a failed probe", e)
	}
	a.Browse(context.Background(), "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	if e := driverError(); e != "mdns browse: A" {
		t.Fatalf("driverError %q: an error that comes back after another is shown again", e)
	}
	mdnsIO.table = usableTable
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); e != "" {
		t.Fatalf("driverError %q after a clean probe", e)
	}
	a.Browse(context.Background(), "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	if e := driverError(); e != "mdns browse: A" {
		t.Fatalf("driverError %q: the same error after a clean probe is shown again", e)
	}
}

// The multicast lock's failures never go to driverError: they are in
// info().p2p.multicastLock ("failed: <reason>" while the acquire is
// retried) and in the log. A clean probe clears driverError while the
// lock still fails, and a lock that is taken after a failure leaves
// another error in driverError alone.
func TestMDNSLockFailureNotInDriverError(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	f := &fakeLockLayer{acquireErr: errors.New("acquire(): java.lang.SecurityException")}
	mdnsLock.mu.Lock()
	oldLayer, oldEvery := mdnsLock.layer, mdnsLock.every
	mdnsLock.layer, mdnsLock.every = f, 10*time.Millisecond
	mdnsLock.mu.Unlock()
	t.Cleanup(func() {
		mdnsLock.mu.Lock()
		mdnsLock.layer, mdnsLock.every = oldLayer, oldEvery
		mdnsLock.mu.Unlock()
	})
	mdnsLock.begin() // a browse session (Browse's begin and end; no watch goroutine)
	waitInfo(t, "the lock failure", func() bool {
		return mdnsDiscoveryInfo()["multicastLock"] == "failed: acquire(): java.lang.SecurityException"
	})
	n := f.calls()
	waitInfo(t, "retries", func() bool { return f.calls() >= n+2 })
	if e := driverError(); e != "" {
		t.Fatalf("driverError %q for a multicast lock failure", e)
	}
	noteMDNSError(errors.New("mdns browse: something else"))
	if p := mdnsProbe(context.Background(), 0); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v", p)
	}
	if e := driverError(); e != "" {
		t.Fatalf("driverError %q after a clean probe while the lock still fails", e)
	}
	noteMDNSError(errors.New("mdns browse: something else"))
	f.set(nil, nil)
	waitInfo(t, "the lock held", func() bool { return mdnsLock.state() == "held" })
	if e := driverError(); e != "mdns browse: something else" {
		t.Fatalf("driverError %q after the lock was taken", e)
	}
	mdnsLock.end()
	waitInfo(t, "the lock released", func() bool { return mdnsLock.state() == "released" })
}

// A browse-only spell inside a window (the browser went browse-only and
// came back before the window ended): what it heard meanwhile does not
// end the watch, and the warning waits for a full window after it.
func TestRxSilenceWindowAfterBrowseOnlySpell(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	var mu sync.Mutex
	var rx, only int64
	oldCount, oldAfter, oldOnly, oldRecheck := rxCount, rxSilenceAfter, browseOnlyCount, rxBrowseOnlyRecheck
	rxCount = func() int64 { mu.Lock(); defer mu.Unlock(); return rx }
	browseOnlyCount = func() int64 { mu.Lock(); defer mu.Unlock(); return only }
	rxSilenceAfter, rxBrowseOnlyRecheck = 200*time.Millisecond, 5*time.Millisecond
	t.Cleanup(func() {
		rxCount, rxSilenceAfter, browseOnlyCount, rxBrowseOnlyRecheck = oldCount, oldAfter, oldOnly, oldRecheck
	})
	set := func(v *int64, n int64) { mu.Lock(); *v = n; mu.Unlock() }
	warned := func() bool { _, ok := mdnsDiscoveryInfo()["multicastWarning"]; return ok }

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rxSessionBegin()
	defer rxSessionEnd()
	watched := make(chan struct{})
	go func() { watchRxSilence(ctx); close(watched) }()
	time.Sleep(40 * time.Millisecond)
	set(&only, 1)
	time.Sleep(40 * time.Millisecond)
	set(&rx, 1) // a unicast answer to a legacy query
	time.Sleep(40 * time.Millisecond)
	set(&only, 0)
	back := time.Now()
	waitInfo(t, "the warning a full window after the spell", warned)
	if d := time.Since(back); d < rxSilenceAfter {
		t.Fatalf("raised %v after the spell, before a full window of %v", d, rxSilenceAfter)
	}
	<-watched
}

// Browse returns only after its silence watch has ended, so nothing of a
// session outlives it (a watch left running would raise a warning, or
// read the counters, after its session).
func TestBrowseWaitsForSilenceWatch(t *testing.T) {
	swapMDNSIO(t, usableTable, okOpener, okOpener)
	old := rxWatchHook
	t.Cleanup(func() { rxWatchHook = old })
	var ended atomic.Bool
	rxWatchHook = func(ctx context.Context) {
		<-ctx.Done()
		time.Sleep(50 * time.Millisecond)
		ended.Store(true)
	}
	d := newMDNSDriver()
	if _, failed := d.(failedDriver); failed {
		t.Fatalf("driver %v", d)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_ = d.Browse(ctx, "_any._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	if !ended.Load() {
		t.Fatal("Browse returned while its silence watch still ran")
	}
}
