package main

import "sync"

// LAN discovery backends, chosen by build target (design r2 §1):
//
//	darwin (iOS, macOS)  discovery_darwin.go   cgo dns_sd driver
//	android              discovery_android.go  our Go mDNS driver + MulticastLock
//	linux, windows       discovery_other.go    the SDK's own (brutella/dnssd)
//
// Each file defines platformInstallDiscovery (installs the driver
// factory and possibility probe into the SDK, once per process, before
// the first SDK open), platformDiscoveryName (info().p2p.discovery),
// platformDiscoveryInfo (extra info().p2p fields, may be nil) and
// platformCheckServiceName (an account option the backend cannot serve
// is refused at open).

var installDiscoveryOnce sync.Once

// installDiscovery runs before every SDK open; the platform part runs once.
func installDiscovery() { installDiscoveryOnce.Do(platformInstallDiscovery) }

// discoveryInfo is merged into info().p2p.
func discoveryInfo() map[string]any {
	m := map[string]any{"discovery": platformDiscoveryName()}
	for k, v := range platformDiscoveryInfo() {
		m[k] = v
	}
	return m
}
