//go:build android || anymdns

package main

// The Android discovery backend: our own mDNS driver (package mdns) over
// the getifaddrs interface table, installed into the SDK in place of
// brutella/dnssd, which enumerates interfaces through netlink and so finds
// none in an Android app. Built for android, and for host tests with the
// anymdns tag (the MulticastLock part is Android-only).

import (
	"context"
	"fmt"
	"sync"
	"time"

	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"
	"github.com/anyproto/any-sync/app/logger"
	"go.uber.org/zap"

	"anyshim/mdns"
)

var discoveryLog = logger.NewNamed("any.discovery")

// discoveryLogf writes one warning line: to the SDK's logger, and on
// Android to logcat (discoveryPlatformLog), because the SDK's logger
// writes to stderr at level error and an app's stderr is not logcat.
func discoveryLogf(format string, args ...any) {
	discoveryWarn(fmt.Sprintf(format, args...))
}

// discoveryWarn is discoveryLogf for a line with structured fields for the
// SDK's logger (logcat gets the line alone).
func discoveryWarn(line string, fields ...zap.Field) {
	discoveryLog.Warn(line, fields...)
	discoveryPlatformLog("any.discovery: " + line)
}

// mdnsState is process-wide, as the accounts of a process share the
// device's network, its port 5353 and the multicast lock.
var mdnsState struct {
	sync.Mutex
	// driverError is the most recent discovery error since the last probe
	// that said possible (the SDK probes before every session); such a
	// probe clears only what was written before it started. Every error
	// overwrites it; only the log lines are deduplicated. The multicast lock's failures are not in it
	// (multicastLock, mcastlock.go).
	driverError string
	// errGen counts the writes of driverError: a probe clears it only
	// when none happened while it ran (an error another account's session
	// noted meanwhile is newer than the probe's start).
	errGen uint64
	// probeLogged is the probe's last log line ("" after a probe with
	// nothing to say): a probe logs only a line that differs from it.
	probeLogged string
	// responder is set while an Announce runs without a responder;
	// respOff counts those Announce calls (one per account).
	responder string
	respOff   int
}

func noteMDNSError(err error) {
	mdnsState.Lock()
	mdnsState.driverError = err.Error()
	mdnsState.errGen++
	mdnsState.Unlock()
}

// mdnsErrGen is the count of driverError writes so far (a probe reads it
// at its start).
func mdnsErrGen() uint64 {
	mdnsState.Lock()
	defer mdnsState.Unlock()
	return mdnsState.errGen
}

// clearMDNSErrorSince clears driverError for a clean probe that started
// at gen, unless an error was written since.
func clearMDNSErrorSince(gen uint64) {
	mdnsState.Lock()
	if mdnsState.errGen == gen {
		mdnsState.driverError = ""
	}
	mdnsState.Unlock()
}

// noteResponder is Config.Responder: each Announce reports off
// (mdns.ErrPortHeld) when it runs without a responder and nil when it
// answers again or ends, in pairs, so the field is set while at least one
// Announce of the process is off.
func noteResponder(off error) {
	mdnsState.Lock()
	defer mdnsState.Unlock()
	if off != nil {
		mdnsState.respOff++
		if mdnsState.respOff == 1 {
			mdnsState.responder = off.Error() + "; browsing only"
			// Logged once per change, outside the hot path.
			go discoveryLogf("%s", mdnsState.responder)
		}
		return
	}
	if mdnsState.respOff > 0 {
		mdnsState.respOff--
	}
	if mdnsState.respOff == 0 {
		mdnsState.responder = ""
	}
}

// mdnsStats is the process's mDNS counters (every account's browser).
var mdnsStats mdns.Stats

// rxCount reads rxFromOthers (a test swaps it).
var rxCount = mdnsStats.RxFromOthers

// browseOnlyCount reads how many browsers run browse-only (a test swaps
// it): they hear only unicast answers to their own queries, so their
// silence says nothing about multicast, and the warning is not raised or
// shown while one runs (info().p2p.responder says why).
var browseOnlyCount = mdnsStats.BrowseOnly

// multicastSilenceWarning is info().p2p.multicastWarning and the log line
// when a browse session with a usable interface has received nothing from
// another device for rxSilenceAfter.
const multicastSilenceWarning = "multicast does not reach this device: client isolation on the network, multicast filtering, or the local-network permission revoked"

// rxSilenceAfter is how long a browse session waits for a packet from
// another device before it says multicast does not reach this device.
var rxSilenceAfter = 30 * time.Second

// rxSilence holds the warning: set with the rxFromOthers count it was
// raised at, shown while the count has not moved, reset when a browse
// session starts and when the last one ends.
var rxSilence struct {
	sync.Mutex
	sessions int
	raised   bool
	at       int64
}

// rxSessionBegin and rxSessionEnd bracket a browse session.
func rxSessionBegin() {
	rxSilence.Lock()
	rxSilence.sessions++
	rxSilence.raised = false
	rxSilence.Unlock()
}

func rxSessionEnd() {
	rxSilence.Lock()
	if rxSilence.sessions > 0 {
		rxSilence.sessions--
	}
	if rxSilence.sessions == 0 {
		rxSilence.raised = false
	}
	rxSilence.Unlock()
}

func multicastWarning() string {
	rxSilence.Lock()
	defer rxSilence.Unlock()
	if rxSilence.raised && rxCount() == rxSilence.at && browseOnlyCount() == 0 {
		return multicastSilenceWarning
	}
	return ""
}

// rxBrowseOnlyRecheck is how often a watch looks whether a browser runs
// browse-only (a test swaps it).
var rxBrowseOnlyRecheck = time.Second

// watchRxSilence raises the warning when nothing from another device
// arrived in rxSilenceAfter of a session while an interface was usable;
// it ends with the session. While a browser runs browse-only its silence,
// and what it hears, say nothing about multicast: a window in which one
// is seen (checked every rxBrowseOnlyRecheck) does not count, and the
// watch waits until none does (a browser moves back to port 5353 once it
// is free), then watches a full window afresh.
// rxWatchHook is watchRxSilence for Browse; tests replace it.
var rxWatchHook = watchRxSilence

func watchRxSilence(ctx context.Context) {
	wait := func(d time.Duration) bool {
		t := time.NewTimer(d)
		defer t.Stop()
		select {
		case <-ctx.Done():
			return false
		case <-t.C:
			return true
		}
	}
	// window waits rxSilenceAfter and says whether no browser ran
	// browse-only meanwhile (false also when ctx ends).
	window := func() bool {
		end := time.Now().Add(rxSilenceAfter)
		for left := rxSilenceAfter; left > 0; left = time.Until(end) {
			if !wait(min(left, rxBrowseOnlyRecheck)) || browseOnlyCount() > 0 {
				return false
			}
		}
		return true
	}
	for {
		for browseOnlyCount() > 0 {
			if !wait(rxBrowseOnlyRecheck) {
				return
			}
		}
		start := rxCount()
		if !window() {
			if ctx.Err() != nil {
				return
			}
			continue
		}
		now := rxCount()
		if now != start {
			return
		}
		table, err := mdnsIO.table()
		if err != nil || len(mdns.Usable(table)) == 0 {
			return
		}
		rxSilence.Lock()
		if ctx.Err() != nil || rxSilence.sessions == 0 {
			rxSilence.Unlock()
			return // the session ended meanwhile
		}
		rxSilence.raised, rxSilence.at = true, now
		rxSilence.Unlock()
		discoveryWarn(fmt.Sprintf("%s (nothing from another device in %v)", multicastSilenceWarning, rxSilenceAfter),
			zap.Duration("after", rxSilenceAfter))
		return
	}
}

// mdnsLock is the process's Wi-Fi multicast lock, held while any browse
// session runs (mcastlock.go).
var mdnsLock = newMulticastLock(platformLockLayer, discoveryLogf)

// mdnsIO is where the driver and the probe read the table and open their
// sockets (a test swaps it).
var mdnsIO = struct {
	table            func() ([]mdns.Iface, error)
	group, ephemeral mdns.Opener
}{readIfTable, mdns.OpenGroup, mdns.OpenEphemeral}

// mdnsSDKDriver adapts mdns.Driver to the SDK's Driver.
type mdnsSDKDriver struct{ d *mdns.Driver }

func newMDNSDriver() sdkp2p.Driver {
	d, err := mdns.New(mdns.Config{
		Table:         mdnsIO.table,
		Open:          mdnsIO.group,
		OpenEphemeral: mdnsIO.ephemeral,
		Stats:         &mdnsStats,
		Logf:          discoveryLogf,
		Error:         noteMDNSError,
		Responder:     noteResponder,
	})
	if err != nil {
		return failedDriver{err}
	}
	return &mdnsSDKDriver{d: d}
}

// failedDriver is a driver New refused: every session ends with its error,
// recorded in driverError and logged as any session's.
type failedDriver struct{ err error }

func (f failedDriver) Announce(ctx context.Context, _ sdkp2p.Announcement) error {
	return sessionError(ctx, "announce", f.err)
}

func (f failedDriver) Browse(ctx context.Context, _ string, _ func(sdkp2p.DiscoveredPeer), _ func(string)) error {
	return sessionError(ctx, "browse", f.err)
}

func (m *mdnsSDKDriver) Announce(ctx context.Context, a sdkp2p.Announcement) error {
	return sessionError(ctx, "announce", m.d.Announce(ctx, a.PeerId, a.ServiceType, a.Port))
}

func (m *mdnsSDKDriver) Browse(ctx context.Context, serviceType string, found func(sdkp2p.DiscoveredPeer), lost func(string)) error {
	mdnsLock.begin()
	defer mdnsLock.end()
	rxSessionBegin()
	defer rxSessionEnd()
	sctx, cancel := context.WithCancel(ctx)
	// The silence watch ends with the session: Browse returns only after
	// it has, so nothing of this session outlives it.
	watched := make(chan struct{})
	go func() { defer close(watched); rxWatchHook(sctx) }()
	defer func() { cancel(); <-watched }()
	return sessionError(ctx, "browse", m.d.Browse(sctx, serviceType, func(peerId string, addrs []string) {
		found(sdkp2p.DiscoveredPeer{PeerId: peerId, Addrs: addrs})
	}, lost))
}

// sessionError records and logs the error a session ends with (the SDK
// logs it only at a level an app does not see) and passes it on.
func sessionError(ctx context.Context, op string, err error) error {
	if err != nil && ctx.Err() == nil {
		err = fmt.Errorf("mdns %s: %w", op, err)
		noteMDNSError(err)
		discoveryLogf("%v", err)
	}
	return err
}

// probeWarn is discoveryWarn for the probe's line (tests replace it).
var probeWarn = discoveryWarn

// mdnsProbe is the SDK's possibility probe: nointerfaces without a usable
// interface, restricted when the OS refuses the table or the mDNS socket
// (EACCES or EPERM: Android 17's local network protection without
// ACCESS_LOCAL_NETWORK), possible when a socket joins and sends on an
// interface, unknown when anything else fails (the SDK then runs no
// session and probes again after its backoff). Every verdict but possible
// comes with an error, which overwrites driverError; possible clears it
// (unless an error was written while the probe ran), even when another
// interface failed: that failure does not stop discovery, so it is only
// logged. The log line is written once per verdict and text: a probe the
// SDK repeats while, say, the permission is missing logs it once.
func mdnsProbe(_ context.Context, _ int) sdkp2p.Possibility {
	gen := mdnsErrGen()
	v, err := mdns.Probe(mdnsIO.table, mdnsIO.group, mdnsIO.ephemeral)
	if v == mdns.Possible {
		clearMDNSErrorSince(gen)
	} else {
		noteMDNSError(fmt.Errorf("mdns probe (%v): %w", v, err))
	}
	line := ""
	switch {
	case v == mdns.Possible && err != nil:
		line = fmt.Sprintf("mdns probe: possible; failed on another interface: %v", err)
	case err != nil:
		line = fmt.Sprintf("mdns probe: %v (%v)", v, err)
	}
	mdnsState.Lock()
	changed := line != mdnsState.probeLogged
	mdnsState.probeLogged = line
	mdnsState.Unlock()
	if changed && line != "" {
		probeWarn(line, zap.String("verdict", v.String()), zap.Error(err))
	}
	return possibilityOf(v)
}

func possibilityOf(v mdns.Verdict) sdkp2p.Possibility {
	switch v {
	case mdns.NoInterfaces:
		return sdkp2p.PossibilityNoInterfaces
	case mdns.Restricted:
		return sdkp2p.PossibilityRestricted
	case mdns.Possible:
		return sdkp2p.PossibilityPossible
	default:
		return sdkp2p.PossibilityUnknown
	}
}

// installMDNSDiscovery puts our driver and probe into the SDK.
func installMDNSDiscovery() {
	sdkp2p.SetDriverFactory(newMDNSDriver)
	sdkp2p.SetPossibilityProbe(mdnsProbe)
}

// mdnsDiscoveryInfo is merged into info().p2p; every field is process-wide.
func mdnsDiscoveryInfo() map[string]any {
	m := map[string]any{"rxFromOthers": int(rxCount()), "multicastLock": mdnsLock.state()}
	if w := multicastWarning(); w != "" {
		m["multicastWarning"] = w
	}
	mdnsState.Lock()
	defer mdnsState.Unlock()
	if mdnsState.driverError != "" {
		m["driverError"] = mdnsState.driverError
	}
	if mdnsState.responder != "" {
		m["responder"] = mdnsState.responder
	}
	return m
}
