//go:build darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"math/rand"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	anysyncsdk "github.com/anyproto/any-sync-sdk"
	"github.com/anyproto/any-sync-sdk/auth"
	"github.com/anyproto/any-sync-sdk/config"
	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"
)

// The dns_sd driver against this Mac's mDNSResponder. The tests that talk
// to it are skipped with -short, like the other network tests; each uses
// a random service type. Outside the command sandbox only: the sandbox
// blocks the mDNSResponder socket.

func TestDnssdServiceNameRule(t *testing.T) {
	for _, ok := range []string{"", "_any._tcp", "_a._tcp", "_fea1a2b3c4d._tcp", "_abcdefghijklmno._tcp", "_a-b-9._tcp"} {
		if err := platformCheckServiceName(ok); err != nil {
			t.Errorf("%q refused: %v", ok, err)
		}
	}
	for _, bad := range []string{"any._tcp", "_any._udp", "_any", "_._tcp", "_abcdefghijklmnop._tcp", "_Any._tcp",
		"_an y._tcp", "_any._tcp.", "_any._tcp.local.", "_a_b._tcp", "x_any._tcp"} {
		if err := platformCheckServiceName(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
	// A pure check: an accepted type is not a type the probe registers.
	before := currentProbeTypes()
	_ = platformCheckServiceName("_fea7._tcp")
	if got := currentProbeTypes(); fmt.Sprint(got) != fmt.Sprint(before) {
		t.Fatalf("the check changed the probe types: %v, was %v", got, before)
	}
}

// probeTypesNow is the counted set (no default).
func probeTypesNow() map[string]int {
	dnssdState.mu.Lock()
	defer dnssdState.mu.Unlock()
	m := map[string]int{}
	for k, v := range dnssdState.probeTypes {
		m[k] = v
	}
	return m
}

// The probe types are counted per account open with p2p on: two accounts
// of one type count twice, a release once only, empty is the default.
func TestDnssdProbeTypesRefcount(t *testing.T) {
	r1 := probeTypeOpening("_fea71._tcp")
	r2 := probeTypeOpening("_fea71._tcp")
	r3 := probeTypeOpening("")
	if m := probeTypesNow(); m["_fea71._tcp"] != 2 || m[defaultServiceType] != 1 {
		t.Fatalf("types %v", m)
	}
	if got := fmt.Sprint(currentProbeTypes()); got != "[_any._tcp _fea71._tcp]" {
		t.Fatalf("probe types %s", got)
	}
	r1()
	r1() // once only
	if m := probeTypesNow(); m["_fea71._tcp"] != 1 {
		t.Fatalf("after one release: %v", m)
	}
	r2()
	r3()
	if m := probeTypesNow(); len(m) != 0 {
		t.Fatalf("after every release: %v", m)
	}
}

// Two types, one refused (NoAuth: not in NSBonjourServices): the verdict
// is restricted and driverError names the refused type, whichever order.
func TestDnssdProbeTwoTypesOneFailing(t *testing.T) {
	orig := probeTypeHook
	defer func() { probeTypeHook = orig }()
	for _, bad := range []string{"_fea81._tcp", "_fea82._tcp"} {
		probeTypeHook = func(_ context.Context, _ int, typ string) probeResult {
			if typ == bad {
				return probeResult{p: sdkp2p.PossibilityRestricted, err: newDnssdError(dnssdNoAuth, "register", typ)}
			}
			return probeResult{p: sdkp2p.PossibilityPossible}
		}
		r1, r2 := probeTypeOpening("_fea81._tcp"), probeTypeOpening("_fea82._tcp")
		p := dnssdProbe(context.Background(), 9)
		r1()
		r2()
		e, _ := platformDiscoveryInfo()["driverError"].(string)
		if p != sdkp2p.PossibilityRestricted || !strings.Contains(e, `"`+bad+`"`) {
			t.Fatalf("bad %s: verdict %v, driverError %q", bad, p, e)
		}
	}
	// An authorization error wins over another type's timeout or failure.
	p, err := combineProbe([]probeResult{
		{p: sdkp2p.PossibilityUnknown, err: newDnssdError(dnssdServiceNotRunning, "browse", "_a._tcp")},
		{p: sdkp2p.PossibilityRestricted},
		{p: sdkp2p.PossibilityRestricted, err: newDnssdError(dnssdPolicyDenied, "browse", "_c._tcp")},
	})
	var de *dnssdError
	if p != sdkp2p.PossibilityRestricted || !errors.As(err, &de) || de.typ != "_c._tcp" {
		t.Fatalf("combine: %v %v", p, err)
	}
	// Possible only when every type is.
	if p, _ := combineProbe([]probeResult{{p: sdkp2p.PossibilityPossible}, {p: sdkp2p.PossibilityUnknown}}); p != sdkp2p.PossibilityUnknown {
		t.Fatalf("possible + unknown = %v", p)
	}
	if p, err := combineProbe([]probeResult{{p: sdkp2p.PossibilityPossible}, {p: sdkp2p.PossibilityPossible}}); p != sdkp2p.PossibilityPossible || err != nil {
		t.Fatalf("possible + possible = %v %v", p, err)
	}
}

// The probe types follow the accounts: an open with p2p on counts its
// type until the close, a failed open and a p2p-disabled open count none.
func TestDnssdProbeTypesFollowAccounts(t *testing.T) {
	typ := randomServiceType()
	cfg := func(p2p bool) acctCfg {
		return acctCfg{base: t.TempDir(), mnemonic: newMnemonic(t), nodeConf: deadNodeConf(t), service: typ, p2p: p2p}
	}
	a, err := openAccount(acctOpts(t, cfg(true)))
	if err != nil {
		t.Fatal(err)
	}
	if n := probeTypesNow()[typ]; n != 1 {
		_ = a.closeNow()
		t.Fatalf("open with p2p on: %s counted %d times", typ, n)
	}
	if err := a.closeNow(); err != nil {
		t.Fatal(err)
	}
	if n, ok := probeTypesNow()[typ]; ok {
		t.Fatalf("closed: %s still counted (%d)", typ, n)
	}

	off, err := openAccount(acctOpts(t, cfg(false)))
	if err != nil {
		t.Fatal(err)
	}
	n, counted := probeTypesNow()[typ]
	_ = off.closeNow()
	if counted {
		t.Fatalf("p2p off: %s counted %d times", typ, n)
	}

	orig := openSDKHook
	openSDKHook = func(context.Context, config.Config, auth.Provider) (*anysyncsdk.SDK, error) {
		if n := probeTypesNow()[typ]; n != 1 {
			t.Errorf("inside the open (the SDK's first probe): %s counted %d times", typ, n)
		}
		return nil, errors.New("open failed")
	}
	_, err = openAccount(acctOpts(t, cfg(true)))
	openSDKHook = orig
	if err == nil {
		t.Fatal("the open did not fail")
	}
	if n, ok := probeTypesNow()[typ]; ok {
		t.Fatalf("failed open: %s still counted (%d)", typ, n)
	}
}

// An account open with a service type dns_sd cannot serve is
// INVALID_ARGUMENT naming the option.
func TestOpenRefusesBadServiceNameOnApple(t *testing.T) {
	_, err := openAccount(acctOpts(t, acctCfg{base: t.TempDir(), mnemonic: newMnemonic(t), nodeConf: deadNodeConf(t),
		service: "_Not_Valid._tcp", p2p: true}))
	if codeOf(err) != codeInvalidArgument || !strings.Contains(err.Error(), "p2p.serviceName") {
		t.Fatalf("open: %v (code %d), want INVALID_ARGUMENT on p2p.serviceName", err, codeOf(err))
	}
}

func TestDnssdErrorVerdicts(t *testing.T) {
	cases := []struct {
		code int32
		want sdkp2p.Possibility
	}{
		{dnssdNoError, sdkp2p.PossibilityPossible},
		{dnssdPolicyDenied, sdkp2p.PossibilityRestricted},
		{dnssdNoAuth, sdkp2p.PossibilityRestricted},
		{dnssdServiceNotRunning, sdkp2p.PossibilityUnknown},
		{dnssdDefunct, sdkp2p.PossibilityUnknown},
		{-65537, sdkp2p.PossibilityUnknown},
	}
	for _, c := range cases {
		if got := possibilityFor(c.code); got != c.want {
			t.Errorf("possibilityFor(%d) = %v, want %v", c.code, got, c.want)
		}
	}
	msg := newDnssdError(dnssdNoAuth, "browse", "_fea9._tcp").Error()
	if !strings.Contains(msg, "NSBonjourServices") || !strings.Contains(msg, `"_fea9._tcp"`) {
		t.Fatalf("NoAuth message names neither the plist key nor the type: %s", msg)
	}
	if msg := newDnssdError(dnssdPolicyDenied, "browse", "_x._tcp").Error(); !strings.Contains(msg, "Local Network") {
		t.Fatalf("PolicyDenied message: %s", msg)
	}
}

// The browser's bookkeeping without mDNSResponder: one found per address
// change, the union over interfaces, lost only when the last interface's
// sighting goes.
func TestDnssdBrowserReports(t *testing.T) {
	var got []string
	b := &browser{
		found:     func(p sdkp2p.DiscoveredPeer) { got = append(got, "found "+p.PeerId+" "+strings.Join(p.Addrs, ",")) },
		lost:      func(id string) { got = append(got, "lost "+id) },
		sightings: map[peerKey]*sighting{}, byRef: map[uint64]peerKey{}, reported: map[string]string{},
	}
	k1, k2 := peerKey{"P", 4}, peerKey{"P", 7}
	b.sightings[k1] = &sighting{port: 5, ips: map[string]bool{}}
	b.report("P") // seen, no address yet: nothing
	b.sightings[k1].ips["10.0.0.2"] = true
	b.report("P")
	b.report("P") // unchanged: nothing
	b.sightings[k2] = &sighting{port: 5, ips: map[string]bool{"10.0.1.2": true}}
	b.report("P")
	b.sightings[k1].port = 6 // re-registered on another port
	b.report("P")
	b.drop(k1)
	b.report("P")
	b.sightings[k2].ips = map[string]bool{} // addresses gone, instance still seen: lost
	b.report("P")
	b.report("P")                          // already lost: nothing
	b.sightings[k2].ips["10.0.1.2"] = true // an address back: found again
	b.report("P")
	b.drop(k2)
	b.report("P")
	b.report("P") // already lost: nothing
	want := []string{"found P 10.0.0.2:5", "found P 10.0.0.2:5,10.0.1.2:5", "found P 10.0.0.2:6,10.0.1.2:5", "found P 10.0.1.2:5",
		"lost P", "found P 10.0.1.2:5", "lost P"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("reports %q\nwant    %q", got, want)
	}

	// Resolve and address events of a live sighting: a new port on the same
	// host is followed (no new address query), an address removed is gone.
	got = nil
	k := peerKey{"Q", 4}
	b.sightings[k] = &sighting{resolveId: 1, addrId: 2, host: "q.local.", port: 7, ips: map[string]bool{"10.0.0.9": true}}
	b.byRef[1], b.byRef[2] = k, k
	b.report("Q")
	b.onRefEvent(dnssdEvent{id: 1, kind: evResolve, host: "q.local.", port: 8})
	b.onRefEvent(dnssdEvent{id: 2, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 0, 10).To4()})
	b.onRefEvent(dnssdEvent{id: 2, kind: evAddr, ipv4: net.IPv4(10, 0, 0, 9).To4()})
	b.onRefEvent(dnssdEvent{id: 99, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 0, 11).To4()}) // released ref
	b.onRefEvent(dnssdEvent{id: 2, kind: evAddr, ipv4: net.IPv4(10, 0, 0, 10).To4()})                       // the last address goes
	want = []string{"found Q 10.0.0.9:7", "found Q 10.0.0.9:8", "found Q 10.0.0.10:8,10.0.0.9:8", "found Q 10.0.0.10:8", "lost Q"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("reports %q\nwant    %q", got, want)
	}
}

// requireDnssd checks mDNSResponder answers at all (a probe of a random
// type) and returns the type. What it does when the test cannot run is
// dnssdTestGate's: with ANY_REQUIRE_LAN set (CI's macOS job), every
// dns_sd test runs and fails rather than skips.
func requireDnssd(t *testing.T) string {
	t.Helper()
	required, ci := os.Getenv("ANY_REQUIRE_LAN") != "", os.Getenv("CI") != ""
	gate := func(msg string, possible bool) {
		switch dnssdTestGate(testing.Short(), ci, required, possible) {
		case "skip":
			t.Skip(msg)
		case "fail":
			t.Fatal(msg + " (ANY_REQUIRE_LAN is set: the dns_sd tests must run)")
		}
	}
	gate("mDNSResponder (-short)", !testing.Short())
	typ := randomServiceType()
	if err := platformCheckServiceName(typ); err != nil {
		t.Fatal(err)
	}
	release := probeTypeOpening(typ)
	t.Cleanup(release)
	if p := dnssdProbe(context.Background(), 9); p != sdkp2p.PossibilityPossible {
		gate(fmt.Sprintf("dns_sd probe says %v (%v): mDNSResponder does not serve this process", p, platformDiscoveryInfo()), false)
	}
	t.Cleanup(func() { requireNoLiveRefs(t) })
	return typ
}

// dnssdTestGate: "run", "skip" or "fail" for a dns_sd test. ANY_REQUIRE_LAN
// (required) turns every skip into a failure; otherwise -short skips, and
// a probe that is not possible skips on CI (a runner may block
// mDNSResponder) and fails anywhere else.
func dnssdTestGate(short, ci, required, possible bool) string {
	switch {
	case !short && possible:
		return "run"
	case required:
		return "fail"
	case short || ci:
		return "skip"
	}
	return "fail"
}

func TestDnssdTestGate(t *testing.T) {
	cases := []struct {
		short, ci, required, possible bool
		want                          string
	}{
		{false, false, false, true, "run"},
		{false, true, true, true, "run"},
		{true, false, false, true, "skip"},
		{true, true, false, false, "skip"},
		{true, true, true, true, "fail"},
		{true, false, true, false, "fail"},
		{false, true, false, false, "skip"},
		{false, true, true, false, "fail"},
		{false, false, false, false, "fail"},
	}
	for _, c := range cases {
		if got := dnssdTestGate(c.short, c.ci, c.required, c.possible); got != c.want {
			t.Errorf("gate(short %v, ci %v, required %v, possible %v) = %s, want %s", c.short, c.ci, c.required, c.possible, got, c.want)
		}
	}
}

func randomServiceType() string { return fmt.Sprintf("_fea%x._tcp", rand.Int31()) }

// requireNoLiveRefs: every ref and event queue of the test's driver calls
// is released once they have returned.
func requireNoLiveRefs(t *testing.T) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for dnssdLive.refs.Load() != 0 || dnssdLive.queues.Load() != 0 {
		if time.Now().After(deadline) {
			t.Fatalf("leaked: %d refs, %d event queues", dnssdLive.refs.Load(), dnssdLive.queues.Load())
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// peerLog records a Browse's callbacks.
type peerLog struct {
	mu     sync.Mutex
	events []string
	addrs  map[string][]string
}

func newPeerLog() *peerLog { return &peerLog{addrs: map[string][]string{}} }

func (l *peerLog) found(p sdkp2p.DiscoveredPeer) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.events = append(l.events, "found "+p.PeerId)
	l.addrs[p.PeerId] = p.Addrs
}

func (l *peerLog) lost(id string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.events = append(l.events, "lost "+id)
	delete(l.addrs, id)
}

func (l *peerLog) has(ev string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, e := range l.events {
		if e == ev {
			return true
		}
	}
	return false
}

func (l *peerLog) addrsOf(id string) []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.addrs[id]
}

func waitFor(t *testing.T, what string, max time.Duration, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(max)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out after %v waiting for %s", max, what)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// runDriver starts f on a goroutine and returns a stop that cancels it and
// waits for it to return.
func runDriver(t *testing.T, f func(ctx context.Context) error) (stop func() error) {
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- f(ctx) }()
	var once sync.Once
	var err error
	stop = func() error {
		once.Do(func() {
			cancel()
			select {
			case err = <-done:
			case <-time.After(5 * time.Second):
				t.Errorf("driver call did not return 5 s after its cancel")
			}
		})
		return err
	}
	t.Cleanup(func() { stop() })
	return stop
}

func ipv4AddrsOnPort(addrs []string, port int) bool {
	if len(addrs) == 0 {
		return false
	}
	for _, a := range addrs {
		host, p, err := splitHostPort(a)
		if err != nil || p != strconv.Itoa(port) || strings.Contains(host, ":") || strings.Count(host, ".") != 3 {
			return false
		}
	}
	return true
}

func splitHostPort(a string) (string, string, error) {
	i := strings.LastIndex(a, ":")
	if i < 0 {
		return "", "", fmt.Errorf("no port in %q", a)
	}
	return a[:i], a[i+1:], nil
}

// Register, browse, resolve: one driver announces, another finds it with
// its IPv4 addresses on the announced port, and loses it when the
// announcement ends.
func TestDnssdAnnounceBrowseResolve(t *testing.T) {
	typ := requireDnssd(t)
	const port = 41234
	a, b := &dnssdDriver{}, &dnssdDriver{}
	log := newPeerLog()
	stopB := runDriver(t, func(ctx context.Context) error { return b.Browse(ctx, typ, log.found, log.lost) })
	stopA := runDriver(t, func(ctx context.Context) error {
		return a.Announce(ctx, sdkp2p.Announcement{PeerId: "PeerA", Port: port, ServiceType: typ})
	})
	waitFor(t, "B finds A", 10*time.Second, func() bool { return log.has("found PeerA") })
	if addrs := log.addrsOf("PeerA"); !ipv4AddrsOnPort(addrs, port) {
		t.Fatalf("PeerA addresses %v, want IPv4 ip:%d", addrs, port)
	}
	if err := stopA(); err != nil {
		t.Fatalf("Announce: %v", err)
	}
	waitFor(t, "B loses A", 10*time.Second, func() bool { return log.has("lost PeerA") })
	if err := stopB(); err != nil {
		t.Fatalf("Browse: %v", err)
	}
}

// A driver's Browse ignores its own Announce and probe instances, and
// still finds another peer.
func TestDnssdSelfFilter(t *testing.T) {
	typ := requireDnssd(t)
	a, other := &dnssdDriver{}, &dnssdDriver{}
	log := newPeerLog()
	runDriver(t, func(ctx context.Context) error {
		return a.Announce(ctx, sdkp2p.Announcement{PeerId: "PeerSelf", Port: 41235, ServiceType: typ})
	})
	waitFor(t, "a.self set", 5*time.Second, func() bool { return a.selfId() == "PeerSelf" })
	runDriver(t, func(ctx context.Context) error {
		return registerOnce(ctx, sdkp2p.Announcement{PeerId: probeInstancePrefix + "0011", Port: 41236, ServiceType: typ})
	})
	runDriver(t, func(ctx context.Context) error { return a.Browse(ctx, typ, log.found, log.lost) })
	runDriver(t, func(ctx context.Context) error {
		return other.Announce(ctx, sdkp2p.Announcement{PeerId: "PeerOther", Port: 41237, ServiceType: typ})
	})
	waitFor(t, "a finds PeerOther", 10*time.Second, func() bool { return log.has("found PeerOther") })
	time.Sleep(time.Second) // what would come, has come
	log.mu.Lock()
	defer log.mu.Unlock()
	for _, e := range log.events {
		if e != "found PeerOther" {
			t.Fatalf("a's browse reported %v, want only PeerOther", log.events)
		}
	}
}

// NameConflict: an older registration of the same peer (another port) is
// still alive. Announce never renames; it retries the same name and
// registers once the old one is gone; the conflict stays in driverError.
func TestDnssdNameConflictRetry(t *testing.T) {
	typ := requireDnssd(t)
	old := dnssdConflictRetry
	dnssdConflictRetry = 300 * time.Millisecond
	defer func() { dnssdConflictRetry = old }()

	stopOld := runDriver(t, func(ctx context.Context) error {
		return registerOnce(ctx, sdkp2p.Announcement{PeerId: "PeerDup", Port: 41240, ServiceType: typ})
	})
	log := newPeerLog()
	runDriver(t, func(ctx context.Context) error { return (&dnssdDriver{}).Browse(ctx, typ, log.found, log.lost) })
	waitFor(t, "the old registration", 10*time.Second, func() bool { return ipv4AddrsOnPort(log.addrsOf("PeerDup"), 41240) })

	d := &dnssdDriver{}
	runDriver(t, func(ctx context.Context) error {
		return d.Announce(ctx, sdkp2p.Announcement{PeerId: "PeerDup", Port: 41241, ServiceType: typ})
	})
	waitFor(t, "a NameConflict", 10*time.Second, func() bool { return d.conflictCount() > 0 })
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "NameConflict") {
		t.Fatalf("driverError %q", e)
	}
	stopOld()
	waitFor(t, "PeerDup on the new port", 15*time.Second, func() bool { return ipv4AddrsOnPort(log.addrsOf("PeerDup"), 41241) })
	// The registration that succeeded leaves driverError: the next clean
	// probe clears it.
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "NameConflict") {
		t.Fatalf("driverError %q after the registration", e)
	}
}

// The probe sees itself, says possible, and records it in info.
func TestDnssdProbePossible(t *testing.T) {
	requireDnssd(t)
	start := time.Now()
	if p := dnssdProbe(context.Background(), 41250); p != sdkp2p.PossibilityPossible {
		t.Fatalf("probe %v", p)
	}
	if took := time.Since(start); took > dnssdProbeTimeout {
		t.Fatalf("probe took %v", took)
	}
	if platformDiscoveryInfo()["probe"] != "possible" {
		t.Fatalf("info %v", platformDiscoveryInfo())
	}
	// A probe that does not see itself in time says restricted (the
	// Local Network alert not answered), with an IPv4 interface up.
	old := dnssdProbeTimeout
	dnssdProbeTimeout = time.Millisecond
	p := dnssdProbe(context.Background(), 41250)
	dnssdProbeTimeout = old
	want := sdkp2p.PossibilityRestricted
	if usable, _ := hasUsableIPv4(); !usable {
		want = sdkp2p.PossibilityNoInterfaces
	}
	if p != want || platformDiscoveryInfo()["probe"] != want.String() {
		t.Fatalf("unanswered probe %v (info %v), want %v", p, platformDiscoveryInfo(), want)
	}
	// A cancelled probe returns at once and says unknown.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if p := dnssdProbe(ctx, 41250); p != sdkp2p.PossibilityUnknown {
		t.Fatalf("cancelled probe %v", p)
	}
}

// Interop with Apple's own dns-sd tool: `dns-sd -B` sees our instance,
// and our Browse sees an instance `dns-sd -R` registers. Opt-in
// (ANY_DNSSD_INTEROP=1): it runs a system tool.
func TestDnssdInteropWithDnsSdTool(t *testing.T) {
	if os.Getenv("ANY_DNSSD_INTEROP") == "" {
		t.Skip("set ANY_DNSSD_INTEROP=1 to run against /usr/bin/dns-sd")
	}
	typ := requireDnssd(t)
	runDriver(t, func(ctx context.Context) error {
		return (&dnssdDriver{}).Announce(ctx, sdkp2p.Announcement{PeerId: "PeerOurs", Port: 41260, ServiceType: typ})
	})
	out := runDnsSd(t, 4*time.Second, "-B", typ, "local.")
	if !strings.Contains(out, "PeerOurs") {
		t.Fatalf("dns-sd -B %s did not see PeerOurs:\n%s", typ, out)
	}

	log := newPeerLog()
	runDriver(t, func(ctx context.Context) error { return (&dnssdDriver{}).Browse(ctx, typ, log.found, log.lost) })
	stopTool := startDnsSd(t, "-R", "PeerTheirs", typ, "local.", "41261")
	waitFor(t, "our Browse finds PeerTheirs", 10*time.Second, func() bool { return ipv4AddrsOnPort(log.addrsOf("PeerTheirs"), 41261) })
	stopTool()
	waitFor(t, "our Browse loses PeerTheirs", 10*time.Second, func() bool { return log.has("lost PeerTheirs") })
}

// runDnsSd runs dns-sd for d (it never exits by itself) and returns its
// output.
func runDnsSd(t *testing.T, d time.Duration, args ...string) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	out, _ := exec.CommandContext(ctx, "/usr/bin/dns-sd", args...).CombinedOutput()
	return string(out)
}

// startDnsSd starts dns-sd in the background; stop kills it and waits.
func startDnsSd(t *testing.T, args ...string) (stop func()) {
	t.Helper()
	cmd := exec.Command("/usr/bin/dns-sd", args...)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	var once sync.Once
	stop = func() {
		once.Do(func() {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		})
	}
	t.Cleanup(stop)
	return stop
}

// A context cancelled while its event queue closes: close must not free
// the queue while the wake closure still runs (no mDNSResponder needed).
func TestEvqCloseRacesCancel(t *testing.T) {
	evqWakeDelay = 200 * time.Microsecond
	defer func() { evqWakeDelay = 0 }()
	before := dnssdLive.wakesAfterFree.Load()
	for i := 0; i < 500; i++ {
		ctx, cancel := context.WithCancel(context.Background())
		q, err := newEvq(ctx)
		if err != nil {
			t.Fatal(err)
		}
		switch i % 3 {
		case 0: // cancelled first: the closure has started or is about to
			cancel()
		case 1: // cancelled concurrently
			go cancel()
		default: // cancelled after the close
			defer cancel()
		}
		q.close()
	}
	time.Sleep(10 * time.Millisecond) // a closure left running ends
	if n := dnssdLive.wakesAfterFree.Load() - before; n != 0 {
		t.Fatalf("%d wake closures ran on a freed queue", n)
	}
	if dnssdLive.queues.Load() != 0 {
		t.Fatalf("%d event queues left", dnssdLive.queues.Load())
	}
}

// Every register, browse and resolve names the "local." domain: a NULL
// domain would reach the wide-area DNS-SD domains the host is configured
// for. Runs with or without mDNSResponder (only the arguments are seen).
func TestDnssdOnlyLocalDomain(t *testing.T) {
	var mu sync.Mutex
	seen := map[int][]string{}
	startObserver = func(kind int, domain string) {
		mu.Lock()
		seen[kind] = append(seen[kind], domain)
		mu.Unlock()
	}
	defer func() { startObserver = nil }()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	typ := randomServiceType()
	_ = registerOnce(ctx, sdkp2p.Announcement{PeerId: "PeerDom", Port: 41270, ServiceType: typ})
	_ = (&dnssdDriver{}).Browse(ctx, typ, func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	_ = probeType(ctx, 41270, typ)
	q, err := newEvq(ctx)
	if err != nil {
		t.Fatal(err)
	}
	b := &browser{q: q, typ: typ, sightings: map[peerKey]*sighting{}, byRef: map[uint64]peerKey{}, reported: map[string]string{}}
	b.add(peerKey{"PeerDom", 0})
	q.close()
	mu.Lock()
	defer mu.Unlock()
	for _, kind := range []int{evRegister, evBrowse, evResolve} {
		if len(seen[kind]) == 0 {
			t.Fatalf("kind %d never started: %v", kind, seen)
		}
		for _, d := range seen[kind] {
			if d != "local." {
				t.Fatalf("kind %d started in domain %q, want local.: %v", kind, d, seen)
			}
		}
	}
}

// fakeRefs stands in for the event queue: a start succeeds unless its
// kind is in fail; wakeAfter is counted, and passed on to wake when set.
type fakeRefs struct {
	next     uint64
	released map[uint64]bool
	fail     map[int]bool
	wakes    int
	waits    []time.Duration // each wakeAfter's d
	wake     func(time.Duration)
	started  atomic.Int64 // read by another goroutine
}

func (f *fakeRefs) start(kind int, _, _, _, _ string, _ int, _ uint32) (uint64, int32) {
	if f.fail[kind] {
		return 0, dnssdServiceNotRunning
	}
	f.next++
	f.started.Add(1)
	return f.next, 0
}

func (f *fakeRefs) release(id uint64) { f.released[id] = true }

func (f *fakeRefs) wakeAfter(d time.Duration) {
	f.wakes++
	f.waits = append(f.waits, d)
	if f.wake != nil {
		f.wake(d)
	}
}

func newTestBrowser(refs refStarter) (*browser, *[]string) {
	var got []string
	b := &browser{q: refs, typ: "_t._tcp",
		found:     func(p sdkp2p.DiscoveredPeer) { got = append(got, "found "+p.PeerId+" "+strings.Join(p.Addrs, ",")) },
		lost:      func(id string) { got = append(got, "lost "+id) },
		sightings: map[peerKey]*sighting{}, byRef: map[uint64]peerKey{}, reported: map[string]string{}}
	return b, &got
}

// resolveTo feeds k's resolve and one address.
func resolveTo(b *browser, k peerKey, host string, ip net.IP) {
	s := b.sightings[k]
	b.onRefEvent(dnssdEvent{id: s.resolveId, kind: evResolve, host: host, port: 9})
	if s := b.sightings[k]; s != nil && s.addrId != 0 {
		b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: ip})
	}
}

// A browse holds at most dnssdMaxSightings sightings (a newcomer evicts the
// oldest unresolved, else the oldest, which is then lost), dnssdMaxPerHost
// per host, dnssdMaxAddrs addresses per sighting; each refusal counts.
func TestDnssdBrowserBounds(t *testing.T) {
	refs := &fakeRefs{released: map[uint64]bool{}}
	b, got := newTestBrowser(refs)
	dropped := dnssdDropped.Load()
	// 63 resolved, each on its own host, then one unresolved.
	for i := 0; i < dnssdMaxSightings-1; i++ {
		k := peerKey{fmt.Sprintf("R%02d", i), 4}
		b.add(k)
		resolveTo(b, k, fmt.Sprintf("h%02d.local.", i), net.IPv4(10, 0, 1, byte(i)).To4())
	}
	b.add(peerKey{"U", 4})
	if len(b.sightings) != dnssdMaxSightings || dnssdDropped.Load() != dropped {
		t.Fatalf("%d sightings, %d dropped", len(b.sightings), dnssdDropped.Load()-dropped)
	}
	b.add(peerKey{"N1", 4}) // evicts U, the only one without an address
	if _, ok := b.sightings[peerKey{"U", 4}]; ok || len(b.sightings) != dnssdMaxSightings || dnssdDropped.Load()-dropped != 1 {
		t.Fatalf("U kept: %d sightings, %d dropped", len(b.sightings), dnssdDropped.Load()-dropped)
	}
	resolveTo(b, peerKey{"N1", 4}, "n1.local.", net.IPv4(10, 0, 2, 1).To4())
	*got = nil
	b.add(peerKey{"N2", 4}) // all resolved: evicts R00, the oldest, which is lost
	if _, ok := b.sightings[peerKey{"R00", 4}]; ok || fmt.Sprint(*got) != "[lost R00]" || dnssdDropped.Load()-dropped != 2 {
		t.Fatalf("R00 kept or not lost: %v, %d dropped", *got, dnssdDropped.Load()-dropped)
	}

	// Per host: the ninth sighting resolving to one host is refused.
	b, got = newTestBrowser(refs)
	dropped = dnssdDropped.Load()
	for i := 0; i < dnssdMaxPerHost; i++ {
		k := peerKey{fmt.Sprintf("S%d", i), 4}
		b.add(k)
		resolveTo(b, k, "flood.local.", net.IPv4(10, 0, 3, 1).To4())
	}
	k := peerKey{"S9", 4}
	b.add(k)
	resolveTo(b, k, "FLOOD.local.", net.IPv4(10, 0, 3, 1).To4())
	if _, ok := b.sightings[k]; ok || dnssdDropped.Load()-dropped != 1 {
		t.Fatalf("ninth on one host kept: %d dropped", dnssdDropped.Load()-dropped)
	}
	if strings.Contains(fmt.Sprint(*got), "S9") {
		t.Fatalf("S9 reported: %v", *got)
	}

	// Per sighting: the ninth address is refused, a known one is not.
	b, _ = newTestBrowser(refs)
	dropped = dnssdDropped.Load()
	k = peerKey{"A", 4}
	b.add(k)
	resolveTo(b, k, "a.local.", net.IPv4(10, 0, 4, 0).To4())
	s := b.sightings[k]
	for i := 1; i <= dnssdMaxAddrs; i++ {
		b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 4, byte(i)).To4()})
	}
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 4, 0).To4()})
	if len(s.ips) != dnssdMaxAddrs || dnssdDropped.Load()-dropped != 1 {
		t.Fatalf("%d addresses, %d dropped", len(s.ips), dnssdDropped.Load()-dropped)
	}
	if platformDiscoveryInfo()["dropped"] == nil {
		t.Fatalf("info has no dropped: %v", platformDiscoveryInfo())
	}
}

// The C event queue holds at most evqMaxEvents: a callback past it drops
// its event and counts it, and a browse reading such a queue ends with an
// error (the SDK starts a fresh session), counted in info.
func TestDnssdEventQueueBound(t *testing.T) {
	old := evqMaxEvents
	evqMaxEvents = 4
	defer func() { evqMaxEvents = old }()
	before := dnssdDroppedEvents.Load()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	q, err := newEvq(ctx)
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 6; i++ {
		q.inject(uint64(100+i), evAddr)
	}
	if n := q.droppedEvents(); n != 2 {
		t.Fatalf("%d dropped, want 2", n)
	}
	b, _ := newTestBrowser(&fakeRefs{released: map[uint64]bool{}})
	done := make(chan error, 1)
	go func() { done <- b.run(ctx, q, 1, func() string { return "" }) }()
	select {
	case err = <-done:
	case <-time.After(2 * time.Second):
		cancel()
		<-done
		q.close()
		t.Fatal("the browse kept reading a queue that dropped events")
	}
	if err == nil || !strings.Contains(err.Error(), "2 events dropped") {
		t.Fatalf("browse over a full queue: %v", err)
	}
	q.close()
	if n := dnssdDroppedEvents.Load() - before; n != 2 {
		t.Fatalf("droppedEvents grew by %d, want 2", n)
	}
	if platformDiscoveryInfo()["droppedEvents"] == nil {
		t.Fatalf("info has no droppedEvents: %v", platformDiscoveryInfo())
	}
	// The bound is on what is queued, not on what ever came: a queue read
	// as it fills drops nothing.
	q2, err := newEvq(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer q2.close()
	for i := 0; i < 3*evqMaxEvents; i++ {
		q2.inject(uint64(i+1), evAddr)
		if _, ok := q2.next(ctx); !ok {
			t.Fatal("no event")
		}
	}
	if n := q2.droppedEvents(); n != 0 {
		t.Fatalf("a drained queue dropped %d", n)
	}
}

// A sighting whose resolve or address query could not start is not left
// waiting: it asks for a wake, and the retry starts it once dns_sd takes
// it, asking again while it still refuses.
func TestDnssdBrowserRetriesFailedStarts(t *testing.T) {
	refs := &fakeRefs{released: map[uint64]bool{}, fail: map[int]bool{evResolve: true}}
	b, got := newTestBrowser(refs)
	now := time.Unix(1000, 0)
	b.now = func() time.Time { return now }
	due := func() { now = now.Add(dnssdRetryMax) }
	k := peerKey{"P", 4}
	b.add(k)
	s := b.sightings[k]
	if s.resolveId != 0 || refs.wakes != 1 {
		t.Fatalf("refused resolve: id %d, %d wakes", s.resolveId, refs.wakes)
	}
	due()
	b.retry() // still refused: asks again
	if s.resolveId != 0 || refs.wakes != 2 {
		t.Fatalf("refused again: id %d, %d wakes", s.resolveId, refs.wakes)
	}
	refs.fail = map[int]bool{evAddr: true}
	due()
	b.retry()
	if s.resolveId == 0 || refs.wakes != 2 {
		t.Fatalf("resolve not retried: id %d, %d wakes", s.resolveId, refs.wakes)
	}
	b.onRefEvent(dnssdEvent{id: s.resolveId, kind: evResolve, host: "p.local.", port: 9})
	if s.addrId != 0 || refs.wakes != 3 {
		t.Fatalf("refused address query: id %d, %d wakes", s.addrId, refs.wakes)
	}
	refs.fail = nil
	due()
	b.retry()
	if s.addrId == 0 {
		t.Fatal("address query not retried")
	}
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 5, 1).To4()})
	if fmt.Sprint(*got) != "[found P 10.0.5.1:9]" {
		t.Fatalf("reports %v", *got)
	}
}

// The browse loop runs the retry when the wake comes: a resolve refused
// at the browse's Add is started a dnssdStartRetry later, with no other
// event in between.
func TestDnssdBrowseLoopRetriesOnWake(t *testing.T) {
	old := dnssdStartRetry
	dnssdStartRetry = 20 * time.Millisecond
	defer func() { dnssdStartRetry = old }()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	q, err := newEvq(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer q.close()
	refs := &fakeRefs{released: map[uint64]bool{}, fail: map[int]bool{evResolve: true}}
	refs.wake = func(time.Duration) { q.wakeAfter(20 * time.Millisecond) }
	b, _ := newTestBrowser(refs)
	b.add(peerKey{"P", 4}) // refused: arms the wake
	refs.fail = nil
	done := make(chan error, 1)
	go func() { done <- b.run(ctx, q, 1, func() string { return "" }) }()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if refs.started.Load() > 0 {
			break
		}
		if time.Now().After(deadline) {
			cancel()
			<-done
			t.Fatal("the refused resolve was never retried")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

// A wake armed and pending when the queue closes never fires on it.
func TestEvqWakeAfterClose(t *testing.T) {
	evqWakeDelay = 200 * time.Microsecond
	defer func() { evqWakeDelay = 0 }()
	before := dnssdLive.wakesAfterFree.Load()
	for i := 0; i < 200; i++ {
		ctx, cancel := context.WithCancel(context.Background())
		q, err := newEvq(ctx)
		if err != nil {
			t.Fatal(err)
		}
		q.wakeAfter(time.Duration(i%3) * 100 * time.Microsecond)
		if i%2 == 0 {
			time.Sleep(50 * time.Microsecond)
		}
		q.close()
		cancel()
	}
	time.Sleep(20 * time.Millisecond)
	if n := dnssdLive.wakesAfterFree.Load() - before; n != 0 || dnssdLive.queues.Load() != 0 {
		t.Fatalf("%d wakes after free, %d queues left", n, dnssdLive.queues.Load())
	}
}

// An error event on an open resolve or address query keeps the sighting:
// the query is released, started again by the retry, and nothing is lost.
func TestDnssdBrowserRestartsFailedQueries(t *testing.T) {
	refs := &fakeRefs{released: map[uint64]bool{}}
	b, got := newTestBrowser(refs)
	now := time.Unix(1000, 0)
	b.now = func() time.Time { return now }
	k := peerKey{"P", 4}
	b.add(k)
	resolveTo(b, k, "p.local.", net.IPv4(10, 0, 6, 1).To4())
	s := b.sightings[k]
	resolveId, addrId := s.resolveId, s.addrId
	b.onRefEvent(dnssdEvent{id: resolveId, kind: evResolve, err: dnssdServiceNotRunning})
	if b.sightings[k] != s || s.resolveId != 0 || !refs.released[resolveId] || refs.wakes != 1 {
		t.Fatalf("resolve error: sighting %v, resolveId %d, released %v, %d wakes", b.sightings[k], s.resolveId, refs.released, refs.wakes)
	}
	b.onRefEvent(dnssdEvent{id: addrId, kind: evAddr, err: dnssdServiceNotRunning})
	if b.sightings[k] != s || s.addrId != 0 || !refs.released[addrId] || refs.wakes != 2 {
		t.Fatalf("address error: sighting %v, addrId %d, released %v, %d wakes", b.sightings[k], s.addrId, refs.released, refs.wakes)
	}
	now = now.Add(dnssdRetryMax)
	b.retry()
	if s.resolveId == 0 || s.addrId == 0 || s.resolveId == resolveId || s.addrId == addrId {
		t.Fatalf("not restarted: resolve %d (was %d), address %d (was %d)", s.resolveId, resolveId, s.addrId, addrId)
	}
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 6, 2).To4()})
	if fmt.Sprint(*got) != "[found P 10.0.6.1:9 found P 10.0.6.1:9,10.0.6.2:9]" {
		t.Fatalf("reports %v", *got)
	}
}

// Past a bound, what was refused comes back: the browse restarts every
// dnssdBrowseRestart while it has refused or evicted anything, the new
// browse's Add brings an evicted instance back, a sighting it does not
// report again within dnssdRestartConfirm is lost, and a sighting that
// refused an address queries its addresses again. Nothing dropped, no
// restart.
func TestDnssdBrowserRestartsAfterDrops(t *testing.T) {
	now := time.Unix(1000, 0)
	refs := &fakeRefs{released: map[uint64]bool{}}
	b, got := newTestBrowser(refs)
	b.now = func() time.Time { return now }
	b.browseId, refs.next = 1, 1
	for i := 0; i < dnssdMaxSightings; i++ {
		k := peerKey{fmt.Sprintf("R%02d", i), 4}
		b.add(k)
		resolveTo(b, k, fmt.Sprintf("h%02d.local.", i), net.IPv4(10, 0, 1, byte(i)).To4())
	}
	now = now.Add(time.Hour)
	if err := b.onWake(); err != nil || refs.released[1] || len(refs.waits) != 0 {
		t.Fatalf("nothing dropped: %v, released %v, waits %v", err, refs.released, refs.waits)
	}
	*got = nil
	b.add(peerKey{"N", 4}) // evicts R00
	if fmt.Sprint(*got) != "[lost R00]" || fmt.Sprint(refs.waits) != fmt.Sprint([]time.Duration{dnssdBrowseRestart}) {
		t.Fatalf("eviction: reports %v, waits %v", *got, refs.waits)
	}
	b.onBrowseEvent(dnssdEvent{id: 1, kind: evBrowse, name: "R05", ifIndex: 4}) // R05 removed: room again
	// Before the restart is due a wake changes nothing.
	now = now.Add(dnssdBrowseRestart - time.Second)
	if err := b.onWake(); err != nil || refs.released[1] {
		t.Fatalf("early wake restarted: %v %v", err, refs.released)
	}
	if w := refs.waits[len(refs.waits)-1]; w != time.Second {
		t.Fatalf("re-armed for %v, want 1s", w)
	}
	now = now.Add(time.Second)
	if err := b.onWake(); err != nil || !refs.released[1] || b.browseId == 1 || b.browseId == 0 {
		t.Fatalf("restart: %v, released %v, browse id %d", err, refs.released, b.browseId)
	}
	if w := refs.waits[len(refs.waits)-1]; w != dnssdRestartConfirm {
		t.Fatalf("confirm wake %v", w)
	}
	// The new browse reports R00 again (and every other but R10).
	*got = nil
	for k := range b.sightings {
		if k.name != "R10" {
			b.onBrowseEvent(dnssdEvent{id: b.browseId, kind: evBrowse, flags: dnssdFlagAdd, name: k.name, ifIndex: 4})
		}
	}
	b.onBrowseEvent(dnssdEvent{id: b.browseId, kind: evBrowse, flags: dnssdFlagAdd, name: "R00", ifIndex: 4})
	resolveTo(b, peerKey{"R00", 4}, "h00.local.", net.IPv4(10, 0, 1, 0).To4())
	if fmt.Sprint(*got) != "[found R00 10.0.1.0:9]" {
		t.Fatalf("after the restart: %v", *got)
	}
	// An old browse's late event is not the new browse's.
	b.onRefEvent(dnssdEvent{id: 1, kind: evBrowse, name: "R20", ifIndex: 4})
	if _, ok := b.sightings[peerKey{"R20", 4}]; !ok {
		t.Fatal("an old browse's Remove dropped R20")
	}
	*got = nil
	now = now.Add(dnssdRestartConfirm)
	if err := b.onWake(); err != nil || fmt.Sprint(*got) != "[lost R10]" {
		t.Fatalf("unconfirmed: %v, reports %v", err, *got)
	}
	if !b.restartAt.IsZero() || !b.confirmBy.IsZero() {
		t.Fatalf("still scheduled: restart %v, confirm %v", b.restartAt, b.confirmBy)
	}

	// An address refused: the restart queries the addresses again.
	k := peerKey{"R30", 4}
	s := b.sightings[k]
	for i := 1; i <= dnssdMaxAddrs; i++ {
		b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 7, byte(i)).To4()})
	}
	oldAddr := s.addrId
	now = now.Add(dnssdBrowseRestart)
	if err := b.onWake(); err != nil {
		t.Fatal(err)
	}
	if !refs.released[oldAddr] || s.addrId == 0 || s.addrId == oldAddr || len(s.ips) != dnssdMaxAddrs {
		t.Fatalf("address query not restarted: released %v, id %d (was %d), ips %v", refs.released[oldAddr], s.addrId, oldAddr, s.ips)
	}

	// A refused new browse ends the Browse.
	for i := 0; b.restartAt.IsZero(); i++ { // until one evicts: a restart scheduled
		b.add(peerKey{fmt.Sprintf("X%d", i), 4})
	}
	refs.fail = map[int]bool{evBrowse: true}
	now = now.Add(dnssdBrowseRestart)
	if err := b.onWake(); err == nil {
		t.Fatal("a refused restart did not end the browse")
	}
}

// One timer at the earliest time asked for: a later wakeAfter does not
// delay an earlier one, an earlier one replaces a later one.
func TestEvqWakeAfterEarliest(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	q, err := newEvq(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer q.close()
	q.wakeAfter(time.Hour)
	q.wakeAfter(20 * time.Millisecond)
	q.wakeAfter(time.Hour)
	woke := make(chan bool, 1)
	go func() {
		ev, ok := q.next(ctx)
		woke <- ok && ev.woken
	}()
	select {
	case ok := <-woke:
		if !ok {
			t.Fatal("no wake")
		}
	case <-time.After(2 * time.Second):
		cancel()
		<-woke
		t.Fatal("the earlier wake waited for the later one")
	}
}

// A callback whose event cannot be allocated counts it as dropped and
// wakes the reader: a browse, a registration and a probe each end on it
// (a browse and a registration with an error the SDK restarts the session
// on, a probe as unknown) instead of waiting for an event that is gone.
func TestDnssdUnallocatedEventEndsEveryReader(t *testing.T) {
	const unallocated = 0 // inject's kind for a failed allocation
	before := dnssdDroppedEvents.Load()
	read := func(name string, f func(ctx context.Context, q *evq) string) {
		t.Helper()
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		q, err := newEvq(ctx)
		if err != nil {
			t.Fatal(err)
		}
		defer q.close()
		done := make(chan string, 1)
		go func() { done <- f(ctx, q) }()
		time.Sleep(20 * time.Millisecond) // the reader waits in next
		q.inject(7, unallocated)
		select {
		case got := <-done:
			if !strings.Contains(got, "1 events dropped") {
				t.Fatalf("%s: %s", name, got)
			}
		case <-time.After(2 * time.Second):
			cancel()
			<-done
			t.Fatalf("%s kept waiting after an event was dropped", name)
		}
	}
	read("browse", func(ctx context.Context, q *evq) string {
		b, _ := newTestBrowser(&fakeRefs{released: map[uint64]bool{}})
		return fmt.Sprint(b.run(ctx, q, 1, func() string { return "" }))
	})
	read("register", func(ctx context.Context, q *evq) string {
		return fmt.Sprint(readRegister(ctx, q, "_t._tcp"))
	})
	read("probe", func(ctx context.Context, q *evq) string {
		r := readProbe(ctx, ctx, q, 1, 2, probeInstancePrefix+"00", "_t._tcp")
		if r.p != sdkp2p.PossibilityUnknown {
			return "verdict " + r.p.String()
		}
		return fmt.Sprint(r.err)
	})
	if n := dnssdDroppedEvents.Load() - before; n != 3 {
		t.Fatalf("droppedEvents grew by %d, want 3", n)
	}
}

// A probe that does not see its instance in time says why in driverError:
// restricted with an IPv4 interface up, nointerfaces without one, unknown
// (with the error) when the interfaces cannot be listed.
func TestDnssdProbeTimeoutNoted(t *testing.T) {
	origIfs, origAddrs := netInterfaces, ifaceAddrs
	defer func() { netInterfaces, ifaceAddrs = origIfs, origAddrs }()
	up := net.Interface{Index: 4, Name: "en9", Flags: net.FlagUp | net.FlagMulticast}
	ifaceAddrs = func(net.Interface) ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: net.IPv4(10, 0, 8, 1), Mask: net.CIDRMask(24, 32)}}, nil
	}
	cases := []struct {
		ifs  func() ([]net.Interface, error)
		want sdkp2p.Possibility
		msg  string
	}{
		{func() ([]net.Interface, error) { return []net.Interface{up}, nil }, sdkp2p.PossibilityRestricted, "probe instance not seen within"},
		{func() ([]net.Interface, error) { return nil, nil }, sdkp2p.PossibilityNoInterfaces, "no usable IPv4 interface"},
		{func() ([]net.Interface, error) { return nil, errors.New("route socket refused") }, sdkp2p.PossibilityUnknown, "route socket refused"},
	}
	for _, c := range cases {
		netInterfaces = c.ifs
		ctx := context.Background()
		pctx, cancel := context.WithTimeout(ctx, 20*time.Millisecond)
		q, err := newEvq(pctx)
		if err != nil {
			t.Fatal(err)
		}
		r := readProbe(ctx, pctx, q, 1, 2, probeInstancePrefix+"00", "_t._tcp")
		q.close()
		cancel()
		if r.p != c.want || r.err == nil || !strings.Contains(r.err.Error(), c.msg) {
			t.Fatalf("%v: verdict %v, error %v", c.want, r.p, r.err)
		}
		orig := probeTypeHook
		probeTypeHook = func(context.Context, int, string) probeResult { return r }
		dnssdProbe(ctx, 9)
		probeTypeHook = orig
		if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, c.msg) {
			t.Fatalf("%v: driverError %q", c.want, e)
		}
	}
}

// A restarted address query keeps the sighting's addresses until the
// restarted browse's confirmation window ends: in between, the sighting
// still counts as resolved (an eviction takes an unresolved one instead)
// and nothing is reported. The query's answers then replace the old ones,
// reported only when they differ; no answer at all loses the instance.
func TestDnssdBrowserAddressRestartKeepsAddresses(t *testing.T) {
	now := time.Unix(1000, 0)
	refs := &fakeRefs{released: map[uint64]bool{}}
	b, all := newTestBrowser(refs)
	b.now = func() time.Time { return now }
	b.browseId, refs.next = 1, 1
	k := peerKey{"A", 4}
	b.add(k)
	resolveTo(b, k, "a.local.", net.IPv4(10, 0, 9, 1).To4())
	s := b.sightings[k]
	addr := func(flags uint32, last ...int) {
		for _, i := range last {
			b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: flags, ipv4: net.IPv4(10, 0, 9, byte(i)).To4()})
		}
	}
	addr(dnssdFlagAdd, 2, 3, 4, 5, 6, 7, 8, 9) // the ninth is refused
	if !s.addrsDropped {
		t.Fatal("no address refused")
	}
	for i := 0; len(b.sightings) < dnssdMaxSightings-1; i++ {
		k := peerKey{fmt.Sprintf("R%02d", i), 4}
		b.add(k)
		resolveTo(b, k, fmt.Sprintf("h%02d.local.", i), net.IPv4(10, 0, 1, byte(i)).To4())
	}
	reportsOfA := func() []string {
		var r []string
		for _, g := range *all {
			if strings.HasPrefix(g, "found A ") || g == "lost A" {
				r = append(r, g)
			}
		}
		*all = nil
		return r
	}
	restart := func() {
		t.Helper()
		now = now.Add(dnssdBrowseRestart)
		if err := b.onWake(); err != nil {
			t.Fatal(err)
		}
		b.onBrowseEvent(dnssdEvent{id: b.browseId, kind: evBrowse, flags: dnssdFlagAdd, name: "A", ifIndex: 4})
	}
	confirm := func() {
		t.Helper()
		now = now.Add(dnssdRestartConfirm)
		if err := b.onWake(); err != nil {
			t.Fatal(err)
		}
	}
	reportsOfA()

	// The same answer: nothing reported, before or after the window.
	restart()
	if len(s.ips) != dnssdMaxAddrs || s.addrId == 0 {
		t.Fatalf("restart: ips %v, address query %d", s.ips, s.addrId)
	}
	b.add(peerKey{"U", 4}) // unresolved, the newest
	b.add(peerKey{"N", 4}) // full: evicts U, not A (the oldest)
	if _, ok := b.sightings[k]; !ok {
		t.Fatal("a sighting whose address query restarted was evicted")
	}
	if _, ok := b.sightings[peerKey{"U", 4}]; ok {
		t.Fatal("U kept")
	}
	addr(dnssdFlagAdd, 1, 2, 3, 4, 5, 6, 7, 8, 9) // the ninth refused again
	if r := reportsOfA(); len(r) != 0 {
		t.Fatalf("during the window: %v", r)
	}
	confirm()
	if r := reportsOfA(); len(r) != 0 || len(s.ips) != dnssdMaxAddrs {
		t.Fatalf("an unchanged answer: %v, ips %v", r, s.ips)
	}

	// A different answer: reported once, at the end of the window.
	addr(0, 1) // a Remove outside the window applies at once
	if r := reportsOfA(); len(r) != 1 {
		t.Fatalf("a Remove: %v", r)
	}
	restart()
	addr(dnssdFlagAdd, 9, 2, 3, 4, 5, 6, 7)
	if r := reportsOfA(); len(r) != 0 {
		t.Fatalf("during the window: %v", r)
	}
	confirm()
	want := "found A 10.0.9.2:9,10.0.9.3:9,10.0.9.4:9,10.0.9.5:9,10.0.9.6:9,10.0.9.7:9,10.0.9.9:9"
	if r := reportsOfA(); fmt.Sprint(r) != "["+want+"]" {
		t.Fatalf("a changed answer: %v", r)
	}

	// A query that failed in the window answered for nothing: the
	// addresses stay.
	s.addrsDropped = true
	b.noteDrop()
	restart()
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, err: dnssdServiceNotRunning})
	confirm()
	if r := reportsOfA(); len(r) != 0 || len(s.ips) != 7 {
		t.Fatalf("a failed query: %v, ips %v", r, s.ips)
	}

	// No answer: the instance has no address left.
	s.addrsDropped = true
	b.noteDrop()
	restart()
	confirm()
	if r := reportsOfA(); fmt.Sprint(r) != "[lost A]" {
		t.Fatalf("no answer: %v", r)
	}
}

// A sighting whose resolve or address query keeps failing is retried
// after 1 s, doubling to at most dnssdRetryMax, and every failure writes
// driverError, so an error that comes back after another one shows again;
// an answer resets the delay.
func TestDnssdBrowserRetryBacksOff(t *testing.T) {
	now := time.Unix(1000, 0)
	refs := &fakeRefs{released: map[uint64]bool{}, fail: map[int]bool{evResolve: true}}
	b, got := newTestBrowser(refs)
	b.now = func() time.Time { return now }
	k := peerKey{"P", 4}
	b.add(k)
	s := b.sightings[k]
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "dns_sd resolve") {
		t.Fatalf("driverError %q", e)
	}
	noteDriverError(errors.New("something else"))
	var waits []time.Duration
	for i := 0; i < 9; i++ {
		d := refs.waits[len(refs.waits)-1]
		waits = append(waits, d)
		// A wake before the retry is due starts nothing and re-arms.
		started := refs.started.Load()
		now = now.Add(d / 2)
		if err := b.onWake(); err != nil || refs.started.Load() != started {
			t.Fatalf("early wake: %v, %d starts", err, refs.started.Load()-started)
		}
		if w := refs.waits[len(refs.waits)-1]; w != d-d/2 {
			t.Fatalf("early wake re-armed for %v, want %v", w, d-d/2)
		}
		now = now.Add(d - d/2)
		if err := b.onWake(); err != nil {
			t.Fatal(err)
		}
	}
	want := []time.Duration{1, 2, 4, 8, 16, 32, 60, 60, 60}
	for i := range want {
		want[i] *= time.Second
	}
	if fmt.Sprint(waits) != fmt.Sprint(want) {
		t.Fatalf("retry delays %v, want %v", waits, want)
	}
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "dns_sd resolve") {
		t.Fatalf("a retry failing again after another error: driverError %q", e)
	}

	// Started, then failing on an event: the delay keeps growing; an
	// answer resets it.
	refs.fail = nil
	now = now.Add(time.Minute)
	if err := b.onWake(); err != nil || s.resolveId == 0 {
		t.Fatalf("not retried: %v, id %d", err, s.resolveId)
	}
	noteDriverError(errors.New("something else"))
	b.onRefEvent(dnssdEvent{id: s.resolveId, kind: evResolve, err: dnssdServiceNotRunning})
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "dns_sd resolve") {
		t.Fatalf("an error event after another error: driverError %q", e)
	}
	if w := refs.waits[len(refs.waits)-1]; w != time.Minute {
		t.Fatalf("an error event after the backoff waits %v", w)
	}
	now = now.Add(time.Minute)
	_ = b.onWake()
	noteDriverError(errors.New("something else"))
	b.onRefEvent(dnssdEvent{id: s.resolveId, kind: evResolve, host: "p.local.", port: 9})
	b.onRefEvent(dnssdEvent{id: s.resolveId, kind: evResolve, err: dnssdServiceNotRunning})
	if w := refs.waits[len(refs.waits)-1]; w != time.Second {
		t.Fatalf("after an answer the retry waits %v, want 1s", w)
	}
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "dns_sd resolve") {
		t.Fatalf("the same error text after an answer: driverError %q", e)
	}
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, err: dnssdDefunct})
	if e, _ := platformDiscoveryInfo()["driverError"].(string); !strings.Contains(e, "getaddrinfo") {
		t.Fatalf("a new error text not noted: %q", e)
	}
	if w := refs.waits[len(refs.waits)-1]; w != 2*time.Second {
		t.Fatalf("a second failure waits %v, want 2s", w)
	}
	now = now.Add(time.Minute)
	_ = b.onWake()
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, flags: dnssdFlagAdd, ipv4: net.IPv4(10, 0, 5, 1).To4()})
	b.onRefEvent(dnssdEvent{id: s.addrId, kind: evAddr, err: dnssdDefunct})
	if w := refs.waits[len(refs.waits)-1]; w != time.Second {
		t.Fatalf("after an address the retry waits %v, want 1s", w)
	}
	if fmt.Sprint(*got) != "[found P 10.0.5.1:9]" {
		t.Fatalf("reports %v", *got)
	}
}

// A registration that succeeds does not clear driverError, whoever noted
// it (the same text may come from another driver or the probe); the next
// clean probe does.
func TestDnssdRegisterDoesNotClearDriverError(t *testing.T) {
	orig := probeTypeHook
	defer func() { probeTypeHook = orig }()
	own := newDnssdError(dnssdNameConflict, "register", "_t._tcp")
	noteDriverError(own)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	q, err := newEvq(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer q.close()
	// An Add, read while the registration runs (the read gets 300 ms for
	// an event already queued), then the end of the registration.
	q.injectFlags(1, evRegister, dnssdFlagAdd)
	done := make(chan error, 1)
	go func() { done <- readRegister(ctx, q, "_t._tcp") }()
	time.Sleep(300 * time.Millisecond)
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if e := dnssdState.lastErr; e != own.Error() {
		t.Fatalf("a registration that succeeded changed driverError: %q", e)
	}
	probeTypeHook = func(context.Context, int, string) probeResult {
		return probeResult{p: sdkp2p.PossibilityPossible}
	}
	dnssdProbe(context.Background(), 9)
	if e := dnssdState.lastErr; e != "" {
		t.Fatalf("a clean probe kept driverError %q", e)
	}
}

// A clean probe clears driverError only when no error was noted while it
// ran: one noted meanwhile (another account's session, another probe)
// stays.
func TestDnssdProbeKeepsErrorNotedWhileItRan(t *testing.T) {
	orig := probeTypeHook
	defer func() { probeTypeHook = orig }()
	noteDriverError(errors.New("before the probe"))
	probeTypeHook = func(context.Context, int, string) probeResult {
		noteDriverError(errors.New("dns_sd browse _t._tcp: error -65569"))
		return probeResult{p: sdkp2p.PossibilityPossible}
	}
	if p := dnssdProbe(context.Background(), 9); p != sdkp2p.PossibilityPossible {
		t.Fatalf("verdict %v", p)
	}
	if e := dnssdState.lastErr; e != "dns_sd browse _t._tcp: error -65569" {
		t.Fatalf("a clean probe erased the error noted while it ran: driverError %q", e)
	}
	probeTypeHook = func(context.Context, int, string) probeResult {
		return probeResult{p: sdkp2p.PossibilityPossible}
	}
	dnssdProbe(context.Background(), 9)
	if e := dnssdState.lastErr; e != "" {
		t.Fatalf("a clean probe with no error noted meanwhile kept driverError %q", e)
	}
}

// A probe whose event queue cannot be allocated is unknown with that
// error, which driverError records (unknown without an error is only a
// probe its context ended).
func TestDnssdProbeQueueFailureNoted(t *testing.T) {
	orig := evqHook
	defer func() { evqHook = orig }()
	evqHook = func(context.Context) (*evq, error) { return nil, errors.New("dns_sd: out of memory") }
	r := probeType(context.Background(), 9, "_t._tcp")
	if r.p != sdkp2p.PossibilityUnknown || r.err == nil || r.err.Error() != "dns_sd probe _t._tcp: dns_sd: out of memory" {
		t.Fatalf("probe %v, %v", r.p, r.err)
	}
	noteDriverError(errors.New("before"))
	if p := dnssdProbe(context.Background(), 9); p != sdkp2p.PossibilityUnknown {
		t.Fatalf("verdict %v", p)
	}
	if e := dnssdState.lastErr; e != "dns_sd probe "+defaultServiceType+": dns_sd: out of memory" {
		t.Fatalf("driverError %q", e)
	}
}

// A browse whose event queue cannot be allocated ends its session with
// that error in driverError, as a registration's and a probe's do.
func TestDnssdBrowseQueueFailureNoted(t *testing.T) {
	orig := evqHook
	defer func() { evqHook = orig }()
	evqHook = func(context.Context) (*evq, error) { return nil, errors.New("dns_sd: out of memory") }
	t.Cleanup(func() {
		dnssdState.mu.Lock()
		dnssdState.lastErr = ""
		dnssdState.mu.Unlock()
	})
	noteDriverError(errors.New("before"))
	const want = "dns_sd browse _t._tcp: dns_sd: out of memory"
	err := (&dnssdDriver{}).Browse(context.Background(), "_t._tcp", func(sdkp2p.DiscoveredPeer) {}, func(string) {})
	if err == nil || err.Error() != want {
		t.Fatalf("browse %v", err)
	}
	if e := dnssdState.lastErr; e != want {
		t.Fatalf("driverError %q", e)
	}
	err = registerOnce(context.Background(), sdkp2p.Announcement{PeerId: "p", ServiceType: "_t._tcp", Port: 9})
	if err == nil || err.Error() != "dns_sd register _t._tcp: dns_sd: out of memory" {
		t.Fatalf("register %v", err)
	}
}

// Within the verdict combineProbe picks, a type with an error wins over
// one without: a type its context ended (unknown, no error) must not hide
// another type's unknown with an error.
func TestCombineProbePrefersAnError(t *testing.T) {
	own := errors.New("dns_sd probe _b._tcp: dns_sd: out of memory")
	p, err := combineProbe([]probeResult{
		{p: sdkp2p.PossibilityUnknown},
		{p: sdkp2p.PossibilityUnknown, err: own},
	})
	if p != sdkp2p.PossibilityUnknown || err != own {
		t.Fatalf("combined %v, %v", p, err)
	}
	// The preference stays within the verdict: restricted still wins over
	// an unknown with an error.
	p, err = combineProbe([]probeResult{
		{p: sdkp2p.PossibilityUnknown, err: own},
		{p: sdkp2p.PossibilityRestricted},
	})
	if p != sdkp2p.PossibilityRestricted || err != nil {
		t.Fatalf("combined %v, %v", p, err)
	}
}

// driverError is the most recent error since the last clean probe: a
// probe that sees its instance on every type clears it, one that fails
// overwrites it, and one that ends without a verdict of its own (its
// context cancelled: unknown, no error) leaves it.
func TestDnssdProbeCleanClearsDriverError(t *testing.T) {
	orig := probeTypeHook
	defer func() { probeTypeHook = orig }()
	errorNow := func() string {
		e, _ := platformDiscoveryInfo()["driverError"].(string)
		return e
	}
	probe := func(r probeResult) {
		probeTypeHook = func(context.Context, int, string) probeResult { return r }
		dnssdProbe(context.Background(), 9)
	}
	noteDriverError(errors.New("dns_sd browse _t._tcp: error -65563"))
	probe(probeResult{p: sdkp2p.PossibilityUnknown})
	if e := errorNow(); e != "dns_sd browse _t._tcp: error -65563" {
		t.Fatalf("a probe without a verdict changed driverError: %q", e)
	}
	probe(probeResult{p: sdkp2p.PossibilityPossible})
	if e := errorNow(); e != "" {
		t.Fatalf("a clean probe kept driverError %q", e)
	}
	unseen := errors.New("dns_sd probe _t._tcp: probe instance not seen within 3s")
	probe(probeResult{p: sdkp2p.PossibilityRestricted, err: unseen})
	if e := errorNow(); e != unseen.Error() {
		t.Fatalf("a failing probe: driverError %q", e)
	}
	noteDriverError(errors.New("browse failed"))
	probe(probeResult{p: sdkp2p.PossibilityRestricted, err: unseen})
	if e := errorNow(); e != unseen.Error() {
		t.Fatalf("the probe's error again after another one: driverError %q", e)
	}
	probe(probeResult{p: sdkp2p.PossibilityPossible})
	if e := errorNow(); e != "" {
		t.Fatalf("a clean probe after a failing one kept driverError %q", e)
	}
}
