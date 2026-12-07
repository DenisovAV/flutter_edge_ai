//go:build darwin && anymdns

package main

// Design §6.3: our Go mDNS driver (the Android backend, built on macOS with
// the anymdns tag) against Apple's mDNSResponder, through Apple's own
// dns-sd tool: `dns-sd -B` sees our responder's instance, `dns-sd -L`
// resolves it to our port and `dns-sd -G v4` its host to an IPv4 address;
// our browser finds an instance `dns-sd -R` registers, with IPv4
// addresses on its port. Opt-in (ANY_DNSSD_INTEROP=1, it runs a system
// tool), outside the command sandbox:
//
//	ANY_DNSSD_INTEROP=1 go test -tags anymdns -run TestMDNSDriverInteropWithDnsSd -v .

import (
	"context"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"
)

func TestMDNSDriverInteropWithDnsSd(t *testing.T) {
	if os.Getenv("ANY_DNSSD_INTEROP") == "" {
		t.Skip("set ANY_DNSSD_INTEROP=1 to run against /usr/bin/dns-sd")
	}
	typ := requireDnssd(t)
	ours := newMDNSDriver()

	// Their side sees ours.
	const ourPort = 41280
	runDriver(t, func(ctx context.Context) error {
		return ours.Announce(ctx, sdkp2p.Announcement{PeerId: "PeerMdns", Port: ourPort, ServiceType: typ})
	})
	if out := runDnsSd(t, 4*time.Second, "-B", typ, "local."); !strings.Contains(out, "PeerMdns") {
		t.Fatalf("dns-sd -B %s did not see our mdns responder's PeerMdns:\n%s", typ, out)
	}
	out := runDnsSd(t, 4*time.Second, "-L", "PeerMdns", typ, "local.")
	m := regexp.MustCompile(`can be reached at (\S+):(\d+)`).FindStringSubmatch(out)
	if m == nil || m[2] != "41280" {
		t.Fatalf("dns-sd -L PeerMdns did not resolve to port %d:\n%s", ourPort, out)
	}
	host := strings.TrimSuffix(m[1], ".") + "."
	out = runDnsSd(t, 4*time.Second, "-G", "v4", host)
	if !regexp.MustCompile(`\s(\d+\.\d+\.\d+\.\d+)\s`).MatchString(out) {
		t.Fatalf("dns-sd -G v4 %s found no IPv4 address:\n%s", host, out)
	}
	t.Logf("dns-sd resolved PeerMdns to %s:%s", m[1], m[2])

	// Ours sees theirs.
	log := newPeerLog()
	runDriver(t, func(ctx context.Context) error { return newMDNSDriver().Browse(ctx, typ, log.found, log.lost) })
	stopTool := startDnsSd(t, "-R", "PeerTheirs", typ, "local.", "41281")
	waitFor(t, "our mdns browser finds PeerTheirs", 15*time.Second, func() bool { return ipv4AddrsOnPort(log.addrsOf("PeerTheirs"), 41281) })
	t.Logf("our mdns browser found PeerTheirs at %v", log.addrsOf("PeerTheirs"))
	stopTool()
}
