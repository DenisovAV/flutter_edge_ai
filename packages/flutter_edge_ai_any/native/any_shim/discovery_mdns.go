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

func discoveryLogf(format string, args ...any) {
	discoveryLog.Warn(fmt.Sprintf(format, args...))
}

// mdnsStats is the process's mDNS counters (every account's browser).
var mdnsStats mdns.Stats

// rxCount reads rxFromOthers (a test swaps it).
var rxCount = mdnsStats.RxFromOthers

// multicastSilenceWarning is info().p2p.multicastWarning and the log line
// when a browse session with a usable interface has received nothing from
// another device for rxSilenceAfter.
const multicastSilenceWarning = "multicast does not reach this device: client isolation on the network, multicast filtering, or the local-network permission revoked"

// rxSilenceAfter is how long a browse session waits for a packet from
// another device before it says multicast does not reach this device.
var rxSilenceAfter = 30 * time.Second

// rxSilence holds the warning: set with the rxFromOthers count it was
// raised at, shown while the count has not moved.
var rxSilence struct {
	sync.Mutex
	raised bool
	at     int64
}

func multicastWarning() string {
	rxSilence.Lock()
	defer rxSilence.Unlock()
	if rxSilence.raised && rxCount() == rxSilence.at {
		return multicastSilenceWarning
	}
	return ""
}

// watchRxSilence raises the warning when nothing from another device
// arrived in the first rxSilenceAfter of a session while an interface was
// usable; it ends with the session.
func watchRxSilence(ctx context.Context) {
	start := rxCount()
	t := time.NewTimer(rxSilenceAfter)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return
	case <-t.C:
	}
	now := rxCount()
	if now != start {
		return
	}
	table, err := readIfTable()
	if err != nil || len(mdns.Usable(table)) == 0 {
		return
	}
	rxSilence.Lock()
	rxSilence.raised, rxSilence.at = true, now
	rxSilence.Unlock()
	discoveryLog.Warn(multicastSilenceWarning, zap.Duration("after", rxSilenceAfter))
}

// mdnsLock is the process's Wi-Fi multicast lock, held while any browse
// session runs (mcastlock.go).
var mdnsLock = newMulticastLock(platformLockLayer, discoveryLogf, nil)

// mdnsSDKDriver adapts mdns.Driver to the SDK's Driver.
type mdnsSDKDriver struct{ d *mdns.Driver }

func newMDNSDriver() sdkp2p.Driver {
	d, err := mdns.New(mdns.Config{
		Table:         readIfTable,
		Open:          mdns.OpenGroup,
		OpenEphemeral: mdns.OpenEphemeral,
		Stats:         &mdnsStats,
		Logf:          discoveryLogf,
	})
	if err != nil {
		return failedDriver{err}
	}
	return &mdnsSDKDriver{d: d}
}

// failedDriver is a driver New refused: every session ends with its error.
type failedDriver struct{ err error }

func (f failedDriver) Announce(context.Context, sdkp2p.Announcement) error { return f.err }

func (f failedDriver) Browse(context.Context, string, func(sdkp2p.DiscoveredPeer), func(string)) error {
	return f.err
}

func (m *mdnsSDKDriver) Announce(ctx context.Context, a sdkp2p.Announcement) error {
	return m.d.Announce(ctx, a.PeerId, a.ServiceType, a.Port)
}

func (m *mdnsSDKDriver) Browse(ctx context.Context, serviceType string, found func(sdkp2p.DiscoveredPeer), lost func(string)) error {
	mdnsLock.begin()
	defer mdnsLock.end()
	sctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go watchRxSilence(sctx)
	return m.d.Browse(sctx, serviceType, func(peerId string, addrs []string) {
		found(sdkp2p.DiscoveredPeer{PeerId: peerId, Addrs: addrs})
	}, lost)
}

// mdnsProbe is the SDK's possibility probe: nointerfaces without a usable
// interface, restricted when the OS refuses the table or the mDNS socket
// (EACCES or EPERM: Android 17's local network protection without
// ACCESS_LOCAL_NETWORK), possible when a socket joins and sends on an
// interface, unknown when anything else fails (the SDK then runs no
// session and probes again after its backoff).
func mdnsProbe(_ context.Context, _ int) sdkp2p.Possibility {
	v, err := mdns.Probe(readIfTable, mdns.OpenGroup, mdns.OpenEphemeral)
	if err != nil || v != mdns.Possible {
		discoveryLog.Warn("mdns probe", zap.String("verdict", v.String()), zap.Error(err))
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

// mdnsDiscoveryInfo is merged into info().p2p.
func mdnsDiscoveryInfo() map[string]any {
	m := map[string]any{"rxFromOthers": int(rxCount()), "multicastLock": mdnsLock.state()}
	if w := multicastWarning(); w != "" {
		m["multicastWarning"] = w
	}
	return m
}
