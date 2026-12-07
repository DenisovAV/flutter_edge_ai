package mdns

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/miekg/dns"
)

const svcType = "_any._tcp"

// watch collects a browser's found/lost reports.
type watch struct {
	mu     sync.Mutex
	events []string // "found <peer> <addrs>" / "lost <peer>"
}

func (w *watch) found(peer string, addrs []string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.events = append(w.events, "found "+peer+" "+strings.Join(addrs, ","))
}

func (w *watch) lost(peer string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.events = append(w.events, "lost "+peer)
}

func (w *watch) has(e string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return slices.Contains(w.events, e)
}

func (w *watch) all() []string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return append([]string(nil), w.events...)
}

func waitFor(t *testing.T, what string, within time.Duration, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(within)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(2 * time.Millisecond)
	}
}

// run starts f in a goroutine under a cancellable context; stop cancels it
// and waits for it to return.
func run(t *testing.T, f func(ctx context.Context) error) (stop func() error) {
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
				err = errors.New("did not stop")
			}
		})
		return err
	}
	t.Cleanup(func() { _ = stop() })
	return stop
}

func isResponse(s sent) bool { return s.msg.Response }

func records(s sent) []dns.RR {
	return append(append([]dns.RR(nil), s.msg.Answer...), s.msg.Extra...)
}

// ------------------------------------------------------------------ table

func TestMergeTable(t *testing.T) {
	rows := []Row{
		{Name: "wlan0", Index: 16, Up: true, Multicast: true},                                 // AF_INET6 row
		{Name: "wlan0", Index: 16, Up: true, Multicast: true, IPv4: net.ParseIP("10.0.2.16")}, // AF_INET row
		{Name: "eth0", Index: 15, Up: true, Multicast: true, IPv4: net.ParseIP("10.0.2.15")},
		{Name: "eth0", Index: 15, Up: true, Multicast: true, IPv4: net.ParseIP("10.0.2.15")}, // repeated
		{Name: "eth0", Index: 15, Up: true, Multicast: true, IPv4: net.ParseIP("10.0.3.15")},
		{Name: "lo", Index: 1, Up: true, Loopback: true, IPv4: net.ParseIP("127.0.0.1")},
		{Name: "rmnet0", Index: 9, Up: true, Multicast: true, PointToPoint: true, IPv4: net.ParseIP("100.64.0.2")},
		{Name: "dummy0", Index: 4, Multicast: true, IPv4: net.ParseIP("192.0.2.1")},         // down
		{Name: "p2p0", Index: 0, Up: true, Multicast: true, IPv4: net.ParseIP("192.0.2.9")}, // no index
		{Name: "v6only", Index: 7, Up: true, Multicast: true},
	}
	table := MergeTable(rows)
	var got []string
	for _, f := range table {
		got = append(got, fmt.Sprintf("%s#%d %v usable=%v", f.Name, f.Index, f.IPv4, f.Usable()))
	}
	want := []string{
		"wlan0#16 [10.0.2.16] usable=true",
		"eth0#15 [10.0.2.15 10.0.3.15] usable=true",
		"lo#1 [127.0.0.1] usable=false",
		"rmnet0#9 [100.64.0.2] usable=false",
		"dummy0#4 [192.0.2.1] usable=false",
		"p2p0#0 [192.0.2.9] usable=false",
		"v6only#7 [] usable=false",
	}
	if !slices.Equal(got, want) {
		t.Fatalf("table:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if n := Usable(table); len(n) != 2 {
		t.Fatalf("usable = %v", n)
	}
	// Order-independent fingerprint; an address change changes it.
	rev := slices.Clone(table)
	slices.Reverse(rev)
	if Fingerprint(rev) != Fingerprint(table) {
		t.Fatal("fingerprint depends on order")
	}
	changed := MergeTable(append(slices.Clone(rows[:5]), Row{Name: "wlan0", Index: 16, Up: true, Multicast: true, IPv4: net.ParseIP("10.0.2.17")}))
	if Fingerprint(changed) == Fingerprint(table) {
		t.Fatal("fingerprint misses an address change")
	}
	// The same address with another prefix is a change too: it moves
	// which legacy askers are on-link.
	wider := slices.Clone(rows)
	wider[1].Mask = net.CIDRMask(16, 32)
	if Fingerprint(MergeTable(wider)) == Fingerprint(table) {
		t.Fatal("fingerprint misses a prefix change")
	}
	for _, f := range table {
		if len(f.Subnets) != len(f.IPv4) {
			t.Fatalf("%s: %d subnets for %d addresses", f.Name, len(f.Subnets), len(f.IPv4))
		}
		for i, n := range f.Subnets {
			if !n.Contains(f.IPv4[i]) {
				t.Fatalf("%s: subnet %v does not hold %v", f.Name, n, f.IPv4[i])
			}
		}
	}
	if ni := table[0].Net(); ni.Index != 16 || ni.Name != "wlan0" {
		t.Fatalf("Net() = %+v", ni)
	}
}

// --------------------------------------------------------------- responder

// The responder announces three times, 1 then 2 gaps apart, with TTL 120,
// an SRV whose target is exactly the A records' owner, an empty TXT, and
// says goodbye (TTL 0) for every record when it stops.
func TestAnnounceThreeTimesThenGoodbye(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	d := a.driver(nil)
	stop := run(t, func(ctx context.Context) error { return d.Announce(ctx, "peerA", svcType, 4242) })
	tm := fastTiming()
	time.Sleep(tm.AnnounceGaps[0] + tm.AnnounceGaps[1] + 100*time.Millisecond)
	ann := n.sentBy("A", isResponse)
	if len(ann) != 3 {
		t.Fatalf("%d announcements, want 3", len(ann))
	}
	// A late tick only lengthens a gap, so the lower bound is exact (it
	// fails gaps that do not grow); the upper one allows runner lateness.
	for i, want := range tm.AnnounceGaps {
		gap := ann[i+1].at.Sub(ann[i].at)
		if gap < want-tm.Tick || gap > want+max(want/2, 40*time.Millisecond) {
			t.Fatalf("gap %d = %v, want ~%v", i, gap, want)
		}
	}
	for _, s := range ann {
		if !s.dst.IP.Equal(Group) || s.dst.Port != Port || s.msg.Id != 0 {
			t.Fatalf("announcement to %v id %d", s.dst, s.msg.Id)
		}
		checkRecordSet(t, records(s), 120, "peerA", 4242, "192.168.1.10")
	}
	if err := stop(); err != nil {
		t.Fatal(err)
	}
	all := n.sentBy("A", isResponse)
	bye := all[len(all)-1]
	checkRecordSet(t, records(bye), 0, "peerA", 4242, "192.168.1.10")
}

func checkRecordSet(t *testing.T, rrs []dns.RR, ttl uint32, peer string, port int, ip string) {
	t.Helper()
	var ptr *dns.PTR
	var srv *dns.SRV
	var txt *dns.TXT
	var as []*dns.A
	for _, rr := range rrs {
		if rr.Header().Ttl != ttl {
			t.Fatalf("TTL %d on %v, want %d", rr.Header().Ttl, rr, ttl)
		}
		switch v := rr.(type) {
		case *dns.PTR:
			ptr = v
		case *dns.SRV:
			srv = v
		case *dns.TXT:
			txt = v
		case *dns.A:
			as = append(as, v)
		}
	}
	if ptr == nil || srv == nil || txt == nil || len(as) == 0 {
		t.Fatalf("incomplete set: %v", rrs)
	}
	inst := peer + "._any._tcp.local."
	if ptr.Hdr.Name != "_any._tcp.local." || ptr.Ptr != inst || ptr.Hdr.Class != dns.ClassINET {
		t.Fatalf("PTR %v", ptr)
	}
	if srv.Hdr.Name != inst || int(srv.Port) != port || srv.Hdr.Class != dns.ClassINET|cacheFlush {
		t.Fatalf("SRV %v", srv)
	}
	if txt.Hdr.Name != inst || len(txt.Txt) != 1 || txt.Txt[0] != "" {
		t.Fatalf("TXT %v", txt)
	}
	for _, a := range as {
		if a.Hdr.Name != srv.Target {
			t.Fatalf("A owner %q != SRV target %q", a.Hdr.Name, srv.Target)
		}
		if a.A.String() != ip {
			t.Fatalf("A %v, want %s", a.A, ip)
		}
	}
	if srv.Target != HostFQDN(peer) || !strings.HasPrefix(srv.Target, "any-") || !strings.HasSuffix(srv.Target, ".local.") {
		t.Fatalf("SRV target %q", srv.Target)
	}
}

// ----------------------------------------------------------------- browser

// One device announces, another browses: found with the SRV port and the
// A address, lost at the goodbye.
func TestBrowseFindsThenLosesOnGoodbye(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	stopA := run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4242) })
	var w watch
	stats := &Stats{}
	run(t, func(ctx context.Context) error { return b.driver(stats).Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "found", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.10:4242") })
	if stats.RxFromOthers() == 0 {
		t.Fatal("rxFromOthers stayed 0 with a peer on the link")
	}
	if err := stopA(); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "lost", 2*time.Second, func() bool { return w.has("lost peerA") })
	// Long after the goodbye nothing is found again.
	time.Sleep(100 * time.Millisecond)
	if got := w.all(); len(got) != 2 {
		t.Fatalf("events %v", got)
	}
}

// A peer that stops answering is lost when its records expire, and the
// browser asks for each record once at 80% of its TTL first.
func TestBrowseTTLExpiryAndRefresh(t *testing.T) {
	n := newFakeNet()
	c := n.host("C", wifi(2, "192.168.1.30"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	s := newService("peerC", svcType, 999)
	ttl := uint32(20) // 200 ms at 10 ms per unit
	pkt, err := response(s.all([]net.IP{net.ParseIP("192.168.1.30")}, ttl), nil)
	if err != nil {
		t.Fatal(err)
	}
	var w watch
	run(t, func(ctx context.Context) error { return b.driver(nil).Browse(ctx, svcType, w.found, w.lost) })
	time.Sleep(10 * time.Millisecond)
	raw := c.open(Port)
	cIf, _ := c.iface(2)
	start := time.Now()
	if err := raw.WriteTo(pkt, cIf.Iface, GroupAddr()); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "found", time.Second, func() bool { return w.has("found peerC 192.168.1.30:999") })
	waitFor(t, "lost", time.Second, func() bool { return w.has("lost peerC") })
	life := time.Since(start)
	if life < 180*time.Millisecond || life > 400*time.Millisecond {
		t.Fatalf("lost after %v, want ~200ms", life)
	}
	refresh := map[string]time.Duration{}
	for _, q := range n.sentBy("B", func(s sent) bool { return !s.msg.Response }) {
		qq := q.msg.Question[0]
		k := dns.TypeToString[qq.Qtype] + " " + qq.Name
		if qq.Qtype != dns.TypePTR && q.at.After(start) {
			if _, seen := refresh[k]; !seen {
				refresh[k] = q.at.Sub(start)
			}
		}
	}
	for _, k := range []string{"SRV peerC._any._tcp.local.", "A " + HostFQDN("peerC")} {
		at, ok := refresh[k]
		if !ok {
			t.Fatalf("no refresh query for %s (queries %v)", k, refresh)
		}
		if at < 150*time.Millisecond || at > 200*time.Millisecond {
			t.Fatalf("refresh for %s at %v, want ~160ms (80%% of 200ms)", k, at)
		}
	}
}

// PTR queries back off from QueryMin, doubling, to QueryMax.
func TestBrowseQueryBackoff(t *testing.T) {
	n := newFakeNet()
	b := n.host("B", wifi(5, "192.168.1.20"))
	var w watch
	stop := run(t, func(ctx context.Context) error { return b.driver(nil).Browse(ctx, svcType, w.found, w.lost) })
	time.Sleep(700 * time.Millisecond)
	_ = stop()
	qs := n.sentBy("B", func(s sent) bool {
		return !s.msg.Response && s.msg.Question[0].Qtype == dns.TypePTR
	})
	tm := fastTiming()
	want := []time.Duration{20, 40, 80, 160, 160}
	if len(qs) < len(want)+1 {
		t.Fatalf("%d queries", len(qs))
	}
	// A late tick only lengthens a gap (the next query is timed from the
	// send), so the lower bound is exact: it fails a backoff that does not
	// double. The upper bound only has to tell the cap from no cap (160
	// against 320 ms): it allows max(w/2, 40 ms) of runner lateness.
	for i, w := range want {
		gap := qs[i+1].at.Sub(qs[i].at)
		w *= time.Millisecond
		if gap < w-tm.Tick || gap > w+max(w/2, 40*time.Millisecond) {
			t.Fatalf("gap %d = %v, want ~%v", i, gap, w)
		}
	}
	for _, q := range qs {
		if q.msg.Question[0].Qclass != dns.ClassINET || q.src.Port != Port || q.msg.Id == 0 {
			t.Fatalf("PTR query %v from %v, want QM from 5353 with our id", q.msg.Question[0], q.src)
		}
	}
}

// One device announcing and browsing at once never reports itself, does not
// answer its own queries, and counts none of its own packets.
func TestOwnPacketsFiltered(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	stats := &Stats{}
	d := a.driver(stats)
	run(t, func(ctx context.Context) error { return d.Announce(ctx, "peerA", svcType, 4242) })
	var w watch
	run(t, func(ctx context.Context) error { return d.Browse(ctx, svcType, w.found, w.lost) })
	time.Sleep(400 * time.Millisecond)
	if got := w.all(); len(got) != 0 {
		t.Fatalf("found itself: %v", got)
	}
	if got := len(n.sentBy("A", isResponse)); got != 3 {
		t.Fatalf("%d responses, want the 3 announcements only (own queries answered?)", got)
	}
	if stats.RxFromOthers() != 0 {
		t.Fatalf("rxFromOthers = %d from own packets", stats.RxFromOthers())
	}
	// Another app on the same device (same address, another peer) is found:
	// own-packet filtering goes by our instance and query ids, not by
	// source address alone.
	other := newDriver(Config{Table: a.table, Open: a.group(), Timing: fastTiming()})
	run(t, func(ctx context.Context) error { return other.Announce(ctx, "peerA2", svcType, 5000) })
	waitFor(t, "same-device peer", 2*time.Second, func() bool { return w.has("found peerA2 192.168.1.10:5000") })
	if stats.RxFromOthers() != 0 {
		t.Fatalf("rxFromOthers = %d from this device's address", stats.RxFromOthers())
	}
}

// An address change says goodbye to the old A record and announces the
// new one; the browser reports the new address. A new interface is
// announced on and an interface that went away is left.
func TestInterfaceChange(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4242) })
	var w watch
	run(t, func(ctx context.Context) error { return b.driver(nil).Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "found", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.10:4242") })

	changedAt := time.Now()
	a.setIfaces(wifi(3, "192.168.1.11"))
	waitFor(t, "new address", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.11:4242") })
	bye := false
	for _, s := range n.sentBy("A", func(s sent) bool { return s.msg.Response && s.at.After(changedAt) }) {
		for _, rr := range records(s) {
			if a, ok := rr.(*dns.A); ok && a.A.String() == "192.168.1.10" && a.Hdr.Ttl == 0 {
				bye = true
			}
		}
	}
	if !bye {
		t.Fatal("no goodbye for the old address")
	}

	eth := fakeIface{iface(7, "eth0", "10.1.0.10"), "wired"}
	addedAt := time.Now()
	a.setIfaces(wifi(3, "192.168.1.11"), eth)
	waitFor(t, "announce on eth0", 2*time.Second, func() bool {
		return len(n.sentBy("A", func(s sent) bool { return s.msg.Response && s.link == "wired" && s.at.After(addedAt) })) >= 3
	})
	for _, s := range n.sentBy("A", func(s sent) bool { return s.msg.Response && s.link == "wired" }) {
		for _, rr := range records(s) {
			if a, ok := rr.(*dns.A); ok && a.A.String() != "10.1.0.10" {
				t.Fatalf("eth0 announced %v: A records are per interface", a.A)
			}
		}
	}
	b.setIfaces() // B's network goes away: nothing usable
	time.Sleep(100 * time.Millisecond)
	stoppedAt := time.Now()
	time.Sleep(100 * time.Millisecond)
	if q := n.sentBy("B", func(s sent) bool { return s.at.After(stoppedAt) }); len(q) != 0 {
		t.Fatalf("B still sends on a gone interface: %d packets", len(q))
	}
}

// An interface whose addresses stay and whose prefix changes (a DHCP
// renew from a /24 to a /23) keeps every record valid: no goodbye goes
// out, the responder re-announces, and a browser keeps the peer without a
// lost. An address that changes gets a goodbye for its own A record only,
// in the packet that announces the new one, so the peer moves without a
// lost either; PTR and SRV goodbyes are for an interface really gone.
func TestInterfaceChangeKeepsValidRecords(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4242) })
	var w watch
	run(t, func(ctx context.Context) error { return b.driver(nil).Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "found", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.10:4242") })

	wide := MergeTable([]Row{{Name: "wlan0", Index: 3, Up: true, Multicast: true, IPv4: net.ParseIP("192.168.1.10"), Mask: net.CIDRMask(23, 32)}})[0]
	changedAt := time.Now()
	a.setIfaces(fakeIface{wide, "lan"})
	waitFor(t, "re-announcement", 2*time.Second, func() bool {
		return len(n.sentBy("A", func(s sent) bool { return s.msg.Response && s.at.After(changedAt) })) >= 3
	})
	byes := func(since time.Time) (other, a []string) {
		for _, s := range n.sentBy("A", func(s sent) bool { return s.msg.Response && s.at.After(since) }) {
			for _, rr := range records(s) {
				if rr.Header().Ttl != 0 {
					continue
				}
				if v, ok := rr.(*dns.A); ok {
					a = append(a, v.A.String())
				} else {
					other = append(other, dns.TypeToString[rr.Header().Rrtype])
				}
			}
		}
		return other, a
	}
	if other, as := byes(changedAt); len(other)+len(as) != 0 {
		t.Fatalf("goodbyes %v %v for a prefix change", other, as)
	}

	movedAt := time.Now()
	a.setIfaces(fakeIface{MergeTable([]Row{{Name: "wlan0", Index: 3, Up: true, Multicast: true, IPv4: net.ParseIP("192.168.1.11"), Mask: net.CIDRMask(23, 32)}})[0], "lan"})
	waitFor(t, "new address", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.11:4242") })
	if other, as := byes(movedAt); len(other) != 0 || !slices.Equal(as, []string{"192.168.1.10"}) {
		t.Fatalf("goodbyes %v, A %v for an address change; want A 192.168.1.10 only", other, as)
	}
	time.Sleep(100 * time.Millisecond)
	if got := w.all(); slices.Contains(got, "lost peerA") {
		t.Fatalf("events %v: the peer was lost on an interface change", got)
	}
}

// With only the PTR heard, the browser asks for the SRV from its group
// socket (port 5353, QM): the answer comes back by multicast with the full
// TTL, never a legacy unicast one capped at 10 s that would flap the peer
// found and lost.
func TestResolveFromGroupSocket(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	// A's announcements and PTR answers lose everything but the PTR; its
	// answers to an SRV query go through whole.
	n.edit = func(from *fakeHost, dst *net.UDPAddr, p []byte) []byte {
		if from != a || !dst.IP.Equal(Group) {
			return p
		}
		m := &dns.Msg{}
		if m.Unpack(p) != nil || !m.Response || !slices.ContainsFunc(m.Answer, func(rr dns.RR) bool { _, ok := rr.(*dns.PTR); return ok }) {
			return p
		}
		var keep []dns.RR
		for _, rr := range m.Answer {
			if _, ok := rr.(*dns.PTR); ok {
				keep = append(keep, rr)
			}
		}
		m.Answer, m.Extra = keep, nil
		out, _ := m.Pack()
		return out
	}
	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4242) })
	var w watch
	run(t, func(ctx context.Context) error { return b.driver(nil).Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "found", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.10:4242") })
	srvQ := n.sentBy("B", func(s sent) bool { return !s.msg.Response && s.msg.Question[0].Qtype == dns.TypeSRV })
	if len(srvQ) == 0 {
		t.Fatal("no SRV query")
	}
	for _, q := range n.sentBy("B", func(s sent) bool { return !s.msg.Response }) {
		if q.src.Port != Port || q.msg.Question[0].Qclass != dns.ClassINET {
			t.Fatalf("query from port %d, class %#x: every query goes QM from 5353", q.src.Port, q.msg.Question[0].Qclass)
		}
	}
	if uni := n.sentBy("A", func(s sent) bool { return s.msg.Response && !s.dst.IP.Equal(Group) }); len(uni) != 0 {
		t.Fatalf("%d unicast answers", len(uni))
	}
	srvA := n.sentBy("A", func(s sent) bool {
		return s.msg.Response && len(s.msg.Answer) > 0 && s.msg.Answer[0].Header().Rrtype == dns.TypeSRV
	})
	if len(srvA) == 0 || srvA[0].msg.Answer[0].Header().Ttl != fastTiming().TTL {
		t.Fatalf("SRV answers %v: want a multicast one with the full TTL", srvA)
	}
	// Found once, never lost while A runs (TTL 120 units = 1.2 s here).
	time.Sleep(1500 * time.Millisecond)
	if got := w.all(); len(got) != 1 {
		t.Fatalf("events %v", got)
	}
}

// ------------------------------------------------------------------- probe

type errConn struct {
	fakeConn
	join, write error
	// failOn, when set, limits the join and write errors to one index.
	failOn int
}

func (e *errConn) hit(ifi Iface) bool { return e.failOn == 0 || e.failOn == ifi.Index }

func (e *errConn) JoinGroup(ifi Iface) error {
	if e.hit(ifi) {
		return e.join
	}
	return nil
}

func (e *errConn) WriteTo(_ []byte, ifi Iface, _ *net.UDPAddr) error {
	if e.hit(ifi) {
		return e.write
	}
	return nil
}

func (e *errConn) Close() error { return nil }

func TestProbeVerdicts(t *testing.T) {
	n := newFakeNet()
	h := n.host("A", wifi(3, "192.168.1.10"))
	two := n.host("T", wifi(3, "192.168.1.11"), fakeIface{iface(4, "eth0", "10.0.0.11"), "wired"})
	none := n.host("N", fakeIface{Iface{Index: 1, Name: "lo", Up: true, Loopback: true, IPv4: []net.IP{net.IPv4(127, 0, 0, 1)}}, "lo"})
	eperm := &net.OpError{Op: "write", Net: "udp", Err: os.NewSyscallError("sendto", syscall.EPERM)}
	eacces := &net.OpError{Op: "listen", Net: "udp", Err: os.NewSyscallError("bind", syscall.EACCES)}
	unreach := &net.OpError{Op: "write", Net: "udp", Err: os.NewSyscallError("sendto", syscall.ENETUNREACH)}
	inUse := &net.OpError{Op: "listen", Err: os.NewSyscallError("bind", syscall.EADDRINUSE)}
	conn := func(join, write error) Opener {
		return func() (PacketConn, error) { return &errConn{join: join, write: write}, nil }
	}
	failOpen := func(err error) Opener { return func() (PacketConn, error) { return nil, err } }
	cases := []struct {
		name      string
		table     func() ([]Iface, error)
		open, eph Opener
		want      Verdict
	}{
		{"usable, all ok", h.table, h.group(), h.ephemeral(), Possible},
		{"no usable interface", none.table, h.group(), h.ephemeral(), NoInterfaces},
		{"table error", func() ([]Iface, error) { return nil, errors.New("getifaddrs: ENOBUFS") }, h.group(), h.ephemeral(), Unknown},
		{"table EACCES", func() ([]Iface, error) { return nil, fmt.Errorf("getifaddrs: %w", syscall.EACCES) }, h.group(), h.ephemeral(), Restricted},
		{"bind EACCES", h.table, failOpen(eacces), h.ephemeral(), Restricted},
		{"bind EPERM", h.table, failOpen(&net.OpError{Op: "listen", Err: os.NewSyscallError("bind", syscall.EPERM)}), h.ephemeral(), Restricted},
		{"bind ENOBUFS", h.table, failOpen(os.NewSyscallError("socket", syscall.ENOBUFS)), h.ephemeral(), Unknown},
		{"join EPERM", h.table, conn(os.NewSyscallError("setsockopt", syscall.EPERM), nil), nil, Restricted},
		{"join ENODEV", h.table, conn(os.NewSyscallError("setsockopt", syscall.ENODEV), nil), nil, Unknown},
		{"join EADDRINUSE (still a member)", h.table, conn(os.NewSyscallError("setsockopt", syscall.EADDRINUSE), nil), nil, Possible},
		{"send EPERM (Android 17 local network protection)", h.table, conn(nil, eperm), nil, Restricted},
		{"send ENETUNREACH", h.table, conn(nil, unreach), nil, Unknown},
		{"send fails on one of two", two.table, func() (PacketConn, error) { return &errConn{write: unreach, failOn: 4}, nil }, nil, Possible},
		{"5353 held: the ephemeral socket sends", h.table, failOpen(inUse), h.ephemeral(), Possible},
		{"5353 held, no ephemeral opener", h.table, failOpen(inUse), nil, Unknown},
		{"5353 held, ephemeral send EPERM", h.table, failOpen(inUse), conn(nil, eperm), Restricted},
		{"5353 held, ephemeral bind EACCES", h.table, failOpen(inUse), failOpen(eacces), Restricted},
	}
	for _, c := range cases {
		got, err := Probe(c.table, c.open, c.eph)
		if got != c.want {
			t.Errorf("%s: %v (%v), want %v", c.name, got, err, c.want)
		}
		if got != Possible && err == nil {
			t.Errorf("%s: %v without an error", c.name, got)
		}
		if got == NoInterfaces && !errors.Is(err, ErrNoInterfaces) {
			t.Errorf("%s: %v with %v, want ErrNoInterfaces", c.name, got, err)
		}
	}
	if Restricted.String() != "restricted" || NoInterfaces.String() != "nointerfaces" || Possible.String() != "possible" || Unknown.String() != "unknown" {
		t.Fatal("verdict names")
	}
}

// A probe's per-interface failures are one line (driverError and logcat
// show it), joined with "; ", and each cause is still found by errors.Is.
func TestProbeFailuresOneLine(t *testing.T) {
	n := newFakeNet()
	two := n.host("T", wifi(3, "192.168.1.11"), fakeIface{iface(4, "eth0", "10.0.0.11"), "wired"})
	unreach := &net.OpError{Op: "write", Net: "udp", Err: os.NewSyscallError("sendto", syscall.ENETUNREACH)}
	got, err := Probe(two.table, func() (PacketConn, error) { return &errConn{write: unreach}, nil }, nil)
	if got != Unknown || err == nil {
		t.Fatalf("%v, %v", got, err)
	}
	if strings.Contains(err.Error(), "\n") || strings.Count(err.Error(), "; ") != 1 {
		t.Fatalf("error text %q, want two failures on one line", err.Error())
	}
	if !errors.Is(err, syscall.ENETUNREACH) {
		t.Fatalf("%v does not wrap ENETUNREACH", err)
	}
	// Comparable, as errors.Join's error is: == on two of them must not
	// panic (a slice type would).
	_, again := Probe(two.table, func() (PacketConn, error) { return &errConn{write: unreach}, nil }, nil)
	if err == again {
		t.Fatal("two probes' errors are one value")
	}
}

// --------------------------------------------------------------- hardening

func newState() *browseState {
	return &browseState{
		svc:      serviceFQDN(svcType),
		ptrs:     map[string]*cached{},
		srvs:     map[string]*srvRec{},
		as:       map[string]map[string]*cached{},
		reported: map[string]string{},
		resolved: map[string]time.Time{},
	}
}

func pkt(t *testing.T, rrs ...dns.RR) packet {
	t.Helper()
	return pktFrom(t, net.IPv4(192, 168, 1, 99), rrs...)
}

func pktFrom(t *testing.T, src net.IP, rrs ...dns.RR) packet {
	t.Helper()
	b, err := response(rrs, nil)
	if err != nil {
		t.Fatal(err)
	}
	return packet{b: b, src: &net.UDPAddr{IP: src, Port: Port}}
}

func resolvedPeer(t *testing.T, d *Driver, st *browseState, now time.Time, src net.IP, peer string, ttl uint32) {
	t.Helper()
	s := newService(peer, svcType, 7)
	d.take(st, pktFrom(t, src, append([]dns.RR{s.ptr(ttl), s.srv(ttl)}, s.a([]net.IP{src}, ttl)...)...), now)
	if !st.complete(strings.ToLower(s.instance)) {
		t.Fatalf("%s not resolved", peer)
	}
}

// One sender cannot take every slot, and a full cache makes room for a
// newcomer instead of refusing it: an instance that never resolved goes
// first, else the one closest to expiry.
func TestBrowseCapEvictsAndQuotas(t *testing.T) {
	d := newDriver(Config{Timing: fastTiming()})
	gap := fastTiming().Resolve
	now := time.Now()

	// Per-source quota.
	st := newState()
	one := net.IPv4(10, 0, 0, 1)
	for i := 0; i < 20; i++ {
		d.take(st, pktFrom(t, one, newService(fmt.Sprintf("s%d", i), svcType, 1).ptr(120)), now)
	}
	if st.fromSource(one.String()) != MaxPerSource || len(st.ptrs) != MaxPerSource {
		t.Fatalf("one source holds %d instances, quota %d", len(st.ptrs), MaxPerSource)
	}
	resolvedPeer(t, d, st, now, net.IPv4(10, 0, 0, 2), "real", 120)

	// Full of resolved peers plus unresolved ones: the newcomer evicts an
	// unresolved instance older than the resolve gap.
	st = newState()
	for i := 0; i < MaxInstances-1; i++ {
		resolvedPeer(t, d, st, now, net.IPv4(10, 1, byte(i), 1), fmt.Sprintf("p%d", i), 120)
	}
	stale := newService("stale", svcType, 1)
	d.take(st, pktFrom(t, net.IPv4(10, 2, 0, 1), stale.ptr(120)), now)
	later := now.Add(gap)
	d.take(st, pktFrom(t, net.IPv4(10, 2, 0, 2), newService("newcomer", svcType, 1).ptr(120)), later)
	if _, ok := st.ptrs[strings.ToLower(stale.instance)]; ok || len(st.ptrs) != MaxInstances {
		t.Fatalf("unresolved instance kept (held %d)", len(st.ptrs))
	}
	if _, ok := st.ptrs[strings.ToLower(instanceFQDN("newcomer", svcType))]; !ok {
		t.Fatal("newcomer refused")
	}

	// Full of resolved peers only: the one closest to expiry goes.
	st = newState()
	for i := 0; i < MaxInstances; i++ {
		ttl := uint32(120)
		if i == 17 {
			ttl = 30
		}
		resolvedPeer(t, d, st, now, net.IPv4(10, 3, byte(i), 1), fmt.Sprintf("q%d", i), ttl)
	}
	resolvedPeer(t, d, st, now, net.IPv4(10, 4, 0, 1), "late", 120)
	if _, ok := st.ptrs[strings.ToLower(instanceFQDN("q17", svcType))]; ok || len(st.ptrs) != MaxInstances {
		t.Fatal("eviction did not take the instance closest to expiry")
	}
}

// A PTR is taken only when it points one label under the browsed service,
// and never for an instance named by one of our own peer ids.
func TestBrowsePTRSpoofing(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	d := a.driver(nil)
	run(t, func(ctx context.Context) error { return d.Announce(ctx, "me", svcType, 1) })
	waitFor(t, "own instance registered", time.Second, func() bool { return d.isOwnPeer("me") })
	st := newState()
	now := time.Now()
	svc := serviceFQDN(svcType)
	for _, target := range []string{
		"x.y." + svc,                // two labels under the service
		"x._other._tcp.local.",      // another service
		svc,                         // the service itself
		"me." + svc,                 // our own instance
		"ME." + svc,                 // our own, other case
		"me._other-svc._tcp.local.", // our peer id under another type is not a child either
	} {
		d.take(st, pkt(t, &dns.PTR{Hdr: hdr(svc, dns.TypePTR, false, 120), Ptr: target}), now)
	}
	if len(st.ptrs) != 0 {
		t.Fatalf("took spoofed PTRs: %v", st.ptrs)
	}
	d2 := newDriver(Config{Timing: fastTiming()})
	d2.addOwnInstance(newService("me", "_two._tcp", 1)) // our id announced under another type
	d2.take(st, pkt(t, &dns.PTR{Hdr: hdr(svc, dns.TypePTR, false, 120), Ptr: "me." + svc}), now)
	d2.take(st, pkt(t, &dns.PTR{Hdr: hdr(svc, dns.TypePTR, false, 120), Ptr: "ME." + svc}), now)
	if len(st.ptrs) != 0 {
		t.Fatal("took an instance named by our own peer id")
	}
	d2.take(st, pkt(t, &dns.PTR{Hdr: hdr(svc, dns.TypePTR, false, 120), Ptr: "peer." + svc}), now)
	if len(st.ptrs) != 1 {
		t.Fatal("a real instance was refused")
	}
}

// What the LAN sends cannot grow the browser's cache without bound: A
// records only for hosts a held SRV targets, SRV only for held instances,
// TTLs cut to MaxTTL, instances and addresses per host capped (counted).
func TestBrowseCacheBounded(t *testing.T) {
	d := newDriver(Config{Timing: fastTiming()})
	st := newState()
	now := time.Now()
	unit := fastTiming().TTLUnit

	// Unsolicited A and SRV records are not held.
	stray := newService("stray", svcType, 1)
	d.take(st, pkt(t, stray.srv(120)), now)
	d.take(st, pkt(t, stray.a([]net.IP{net.IPv4(10, 0, 0, 1)}, 120)...), now)
	d.take(st, pkt(t, &dns.A{Hdr: hdr("random.local.", dns.TypeA, true, 120), A: net.IPv4(10, 0, 0, 2)}), now)
	if len(st.srvs) != 0 || len(st.as) != 0 {
		t.Fatalf("held unsolicited records: srv %d, a %d", len(st.srvs), len(st.as))
	}

	// A huge TTL is cut to MaxTTL.
	big := newService("big", svcType, 2)
	d.take(st, pkt(t, append([]dns.RR{big.ptr(0xffffffff), big.srv(0xffffffff)}, big.a([]net.IP{net.IPv4(10, 0, 0, 3)}, 0xffffffff)...)...), now)
	limit := now.Add(MaxTTL * unit)
	if p := st.ptrs[strings.ToLower(big.instance)]; p == nil || p.expires.After(limit) {
		t.Fatalf("PTR held until %v, limit %v", p, limit)
	}
	if s := st.srvs[strings.ToLower(big.instance)]; s == nil || s.expires.After(limit) {
		t.Fatal("SRV TTL not cut")
	}
	for _, c := range st.as[strings.ToLower(big.host)] {
		if c.expires.After(limit) {
			t.Fatal("A TTL not cut")
		}
	}

	// Addresses per host are capped.
	var ips []net.IP
	for i := 0; i < 20; i++ {
		ips = append(ips, net.IPv4(10, 1, 0, byte(i+1)))
	}
	before := d.cfg.Stats.Dropped()
	d.take(st, pkt(t, big.a(ips, 120)...), now)
	if n := len(st.as[strings.ToLower(big.host)]); n != MaxAddrsPerHost {
		t.Fatalf("%d addresses held, cap %d", n, MaxAddrsPerHost)
	}
	if got := d.cfg.Stats.Dropped() - before; got != int64(20-MaxAddrsPerHost) {
		t.Fatalf("dropped %d addresses", got)
	}

	// Instances are capped: a flood from many sources keeps the count at
	// MaxInstances by evicting, never more.
	before = d.cfg.Stats.Dropped()
	for i := 0; i < 100; i++ {
		s := newService(fmt.Sprintf("flood%d", i), svcType, 3)
		d.take(st, pktFrom(t, net.IPv4(10, 9, byte(i/8), byte(i%8+1)), s.ptr(120)), now)
	}
	if len(st.ptrs) != MaxInstances {
		t.Fatalf("%d instances held, cap %d", len(st.ptrs), MaxInstances)
	}
	if got := d.cfg.Stats.Dropped() - before; got != int64(100+1-MaxInstances) {
		t.Fatalf("dropped %d instances", got)
	}
	// The flood never resolved, so the one complete peer survives it.
	if !st.complete(strings.ToLower(big.instance)) {
		t.Fatal("a resolved peer was evicted by unresolved newcomers")
	}

	// A goodbye of an instance drops its SRV and its host's addresses.
	d.take(st, pkt(t, big.ptr(0)), now)
	if st.srvs[strings.ToLower(big.instance)] != nil || st.as[strings.ToLower(big.host)] != nil {
		t.Fatal("SRV/A outlive their instance")
	}

	// QU bookkeeping does not outlive its gap.
	gap := 20 * time.Millisecond
	st.incomplete(now, gap)
	if len(st.resolved) == 0 {
		t.Fatal("no QU asked for the incomplete instances")
	}
	for k := range st.ptrs {
		delete(st.ptrs, k)
	}
	st.incomplete(now.Add(gap), gap)
	if len(st.resolved) != 0 {
		t.Fatalf("%d stale QU entries kept", len(st.resolved))
	}
}

// A legacy query (source port not 5353) is answered unicast only when its
// source is on the subnet of the interface it arrived on: a spoofed
// off-link source gets nothing, so the responder is no reflector.
func TestLegacyAnswerOnlyOnLink(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	on := n.host("ON", wifi(4, "192.168.1.40"))
	off := n.host("OFF", fakeIface{iface(6, "wlan0", "203.0.113.5"), "lan"}) // same link, other subnet
	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4242) })
	time.Sleep(200 * time.Millisecond) // announcements done
	q, _ := query(77, serviceFQDN(svcType), dns.TypePTR)
	for _, h := range []*fakeHost{off, on} {
		c := h.open(0)
		f := h.ifaces[0]
		if err := c.WriteTo(q, f.Iface, GroupAddr()); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(100 * time.Millisecond)
	uni := n.sentBy("A", func(s sent) bool { return s.msg.Response && !s.dst.IP.Equal(Group) })
	if len(uni) != 1 || !uni[0].dst.IP.Equal(net.IPv4(192, 168, 1, 40)) {
		var to []string
		for _, u := range uni {
			to = append(to, u.dst.String())
		}
		t.Fatalf("unicast answers to %v, want only the on-link asker", to)
	}
}

// The Apple driver's possibility probe registers "any-probe-<hex>" under
// the same service type for a few seconds: never reported as a peer.
func TestBrowseIgnoresProbeInstances(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	run(t, func(ctx context.Context) error {
		return a.driver(nil).Announce(ctx, "any-probe-1f2e3d4c", svcType, 4242)
	})
	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "Any-Probe-77", svcType, 4243) })
	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4244) })
	var w watch
	run(t, func(ctx context.Context) error { return b.driver(nil).Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "real peer", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.10:4244") })
	time.Sleep(100 * time.Millisecond)
	if got := w.all(); len(got) != 1 {
		t.Fatalf("events %v: probe instances reported", got)
	}
}

// A timing the loops cannot run on is refused at New: a negative interval
// (a ticker panics on it) or a backoff floor above its cap, both set by
// the caller. Zero fields take the defaults.
func TestTimingRejected(t *testing.T) {
	bad := map[string]func(*Timing){
		"negative Tick":       func(t *Timing) { t.Tick = -time.Millisecond },
		"negative Poll":       func(t *Timing) { t.Poll = -time.Second },
		"negative QueryMin":   func(t *Timing) { t.QueryMin = -time.Second },
		"negative Resolve":    func(t *Timing) { t.Resolve = -1 },
		"negative TTLUnit":    func(t *Timing) { t.TTLUnit = -1 },
		"negative gap":        func(t *Timing) { t.AnnounceGaps = []time.Duration{time.Second, -time.Second} },
		"QueryMin > QueryMax": func(t *Timing) { t.QueryMin, t.QueryMax = 2*time.Second, time.Second },
	}
	for name, edit := range bad {
		tm := fastTiming()
		edit(&tm)
		if _, err := New(Config{Timing: tm}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// The caller's fields are checked, not the defaults that fill the
	// others: a floor above the default cap raises the cap to it, a cap
	// below the default floor lowers the floor, and an error never names a
	// value the caller did not set.
	d, err := New(Config{Timing: Timing{QueryMin: 2 * time.Minute}})
	if err != nil {
		t.Fatalf("QueryMin above the default QueryMax: %v", err)
	}
	if tm := d.cfg.Timing; tm.QueryMin != 2*time.Minute || tm.QueryMax != 2*time.Minute {
		t.Fatalf("QueryMin above the default QueryMax: %v..%v", tm.QueryMin, tm.QueryMax)
	}
	d, err = New(Config{Timing: Timing{QueryMax: 500 * time.Millisecond}})
	if err != nil {
		t.Fatalf("QueryMax below the default QueryMin: %v", err)
	}
	if tm := d.cfg.Timing; tm.QueryMin != 500*time.Millisecond || tm.QueryMax != 500*time.Millisecond {
		t.Fatalf("QueryMax below the default QueryMin: %v..%v", tm.QueryMin, tm.QueryMax)
	}
	if _, err := New(Config{Timing: Timing{QueryMin: -time.Second}}); err == nil || strings.Contains(err.Error(), "QueryMax") {
		t.Fatalf("negative QueryMin: %v", err)
	}
	d, err = New(Config{})
	if err != nil {
		t.Fatalf("zero timing: %v", err)
	}
	if d.cfg.Timing.Tick <= 0 || d.cfg.Timing.Poll <= 0 || d.cfg.Timing.QueryMin > d.cfg.Timing.QueryMax {
		t.Fatalf("defaults %+v", d.cfg.Timing)
	}
}

// joinConn is a fake socket whose joins fail per interface index, and
// which may report an option that failed at open.
type joinConn struct {
	*fakeConn
	joinErr map[int]error
	warn    error
}

func (c *joinConn) JoinGroup(ifi Iface) error {
	if err := c.joinErr[ifi.Index]; err != nil {
		return err
	}
	return c.fakeConn.JoinGroup(ifi)
}

func (c *joinConn) OpenWarning() error { return c.warn }

// A join refused with EADDRINUSE means the socket is still a member (a
// LeaveGroup that failed): the interface counts as joined. Another join
// error while an interface joined, and an option that failed at open, are
// logged and do not reach Config.Error (discovery runs); a packet that
// cannot be built reaches Config.Error as well as the log.
func TestDriverReportsErrors(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"), fakeIface{iface(4, "eth0", "10.0.0.10"), "wired"})
	var mu sync.Mutex
	var errs, logs []string
	cfg := Config{
		Table:  a.table,
		Timing: fastTiming(),
		Logf: func(format string, args ...any) {
			mu.Lock()
			logs = append(logs, fmt.Sprintf(format, args...))
			mu.Unlock()
		},
		Error: func(err error) {
			mu.Lock()
			errs = append(errs, err.Error())
			mu.Unlock()
		},
	}
	got := func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), errs...)
	}
	inUse := os.NewSyscallError("setsockopt", syscall.EADDRINUSE)
	cfg.Open = func() (PacketConn, error) {
		return &joinConn{fakeConn: a.open(Port), joinErr: map[int]error{3: inUse}}, nil
	}
	d := newDriver(cfg)
	_, set, err := d.open(nil)
	if err != nil {
		t.Fatalf("open with an EADDRINUSE join: %v", err)
	}
	if _, ok := set.byIndex[3]; !ok || len(set.byIndex) != 2 {
		t.Fatalf("joined %v, want both interfaces", set.byIndex)
	}
	if e := got(); len(e) != 0 {
		t.Fatalf("errors %v for an EADDRINUSE join", e)
	}

	cfg.Open = func() (PacketConn, error) {
		return &joinConn{fakeConn: a.open(Port), joinErr: map[int]error{4: os.NewSyscallError("setsockopt", syscall.ENODEV)},
			warn: errors.New("multicast TTL 255: no")}, nil
	}
	d = newDriver(cfg)
	if _, set, err = d.open(nil); err != nil || len(set.byIndex) != 1 {
		t.Fatalf("open: %v %v", err, set)
	}
	if e := got(); len(e) != 0 {
		t.Fatalf("errors %v while wlan0 runs", e)
	}
	mu.Lock()
	l := strings.Join(logs, "\n")
	mu.Unlock()
	if !strings.Contains(l, "join eth0 (#4)") || !strings.Contains(l, "multicast TTL 255") {
		t.Fatalf("log %q", l)
	}

	// A peer id longer than a DNS label: the announcement cannot be built.
	d = newDriver(Config{Table: a.table, Open: a.group(), Timing: fastTiming(), Error: cfg.Error})
	stop := run(t, func(ctx context.Context) error { return d.Announce(ctx, strings.Repeat("p", 70), svcType, 1) })
	waitFor(t, "pack failure", time.Second, func() bool { return strings.Contains(strings.Join(got(), "\n"), "announcement of") })
	_ = stop()
}

// Port 5353 held by a responder that does not share it (Android 12-13's
// mdnsd binds it with SO_REUSEPORT only): the browser runs browse-only
// from an ephemeral port with legacy queries, finds the peer from the
// unicast answers and keeps it although their TTL is at most 10; the
// responder is off and says so, without ending the session, and comes
// back once the port is free.
func TestBrowseOnlyWhenPortHeld(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	inUse := &net.OpError{Op: "listen", Net: "udp4", Err: os.NewSyscallError("bind", syscall.EADDRINUSE)}
	b.setGroupErr(inUse)
	var mu sync.Mutex
	var states []string
	// Legacy answers carry TTL 10; at fastTiming's 10 ms unit that is
	// 100 ms, and the refreshes at 80-95% of it leave 20 ms, which a
	// Windows runner's timer granularity (~15.6 ms) can miss. B's TTL unit
	// and query intervals are 4x: 400 ms with an 80 ms window, and queries
	// still spaced past the TTL (QueryMax 640 ms), so only the refreshes
	// keep the peer. On a device the TTL is 10 s.
	bt := fastTiming()
	bt.TTLUnit = 40 * time.Millisecond
	bt.QueryMin, bt.QueryMax, bt.Resolve = 80*time.Millisecond, 640*time.Millisecond, 80*time.Millisecond
	cfg := Config{Table: b.table, Open: b.group(), OpenEphemeral: b.ephemeral(), Timing: bt,
		Responder: func(off error) {
			mu.Lock()
			defer mu.Unlock()
			s := "on"
			if off != nil {
				s = off.Error()
			}
			if len(states) == 0 || states[len(states)-1] != s {
				states = append(states, s)
			}
		}}
	last := func() []string { mu.Lock(); defer mu.Unlock(); return append([]string(nil), states...) }

	run(t, func(ctx context.Context) error { return a.driver(nil).Announce(ctx, "peerA", svcType, 4242) })
	bd := newDriver(cfg)
	annDone := make(chan error, 1)
	stopAnn := run(t, func(ctx context.Context) error {
		err := bd.Announce(ctx, "peerB", svcType, 4243)
		annDone <- err
		return err
	})
	var w watch
	run(t, func(ctx context.Context) error { return bd.Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "found over legacy queries", 2*time.Second, func() bool { return w.has("found peerA 192.168.1.10:4242") })
	// Five legacy TTLs (400 ms each here): refreshed, never lost.
	time.Sleep(2 * time.Second)
	if got := w.all(); len(got) != 1 {
		t.Fatalf("events %v: legacy TTLs flap the peer", got)
	}
	for _, q := range n.sentBy("B", func(s sent) bool { return !s.msg.Response }) {
		if q.src.Port == Port {
			t.Fatal("a query from 5353 while the port is held")
		}
	}
	uni := n.sentBy("A", func(s sent) bool { return s.msg.Response && s.dst.Port != Port })
	if len(uni) == 0 {
		t.Fatal("no unicast (legacy) answer")
	}
	if got := last(); len(got) != 1 || got[0] != ErrPortHeld.Error() {
		t.Fatalf("responder states %v", got)
	}
	select {
	case err := <-annDone:
		t.Fatalf("Announce returned (%v): it must keep the session", err)
	default:
	}
	if r := n.sentBy("B", isResponse); len(r) != 0 {
		t.Fatalf("B answered %d times without a responder", len(r))
	}

	if bd.cfg.Stats.BrowseOnly() != 1 {
		t.Fatalf("BrowseOnly %d while browsing only", bd.cfg.Stats.BrowseOnly())
	}

	// The port is free again: the responder comes back within a poll, and
	// the browser moves back to the group socket, keeping the peer.
	freedAt := time.Now()
	b.setGroupErr(nil)
	waitFor(t, "responder back", time.Second, func() bool { g := last(); return len(g) == 2 && g[1] == "on" })
	waitFor(t, "B announces", time.Second, func() bool { return len(n.sentBy("B", isResponse)) > 0 })
	waitFor(t, "B queries from 5353", time.Second, func() bool {
		return len(n.sentBy("B", func(s sent) bool { return !s.msg.Response && s.src.Port == Port && s.at.After(freedAt) })) > 0
	})
	time.Sleep(300 * time.Millisecond)
	switched := time.Now()
	time.Sleep(300 * time.Millisecond)
	if q := n.sentBy("B", func(s sent) bool { return !s.msg.Response && s.src.Port != Port && s.at.After(switched) }); len(q) != 0 {
		t.Fatalf("%d queries from the ephemeral port after the switch back", len(q))
	}
	if got := w.all(); len(got) != 1 {
		t.Fatalf("events %v across the switch back", got)
	}
	if bd.cfg.Stats.BrowseOnly() != 0 {
		t.Fatalf("BrowseOnly %d after the switch back", bd.cfg.Stats.BrowseOnly())
	}
	if err := stopAnn(); err != nil {
		t.Fatal(err)
	}
}

// Config.Responder hears each Announce's responder go off and come back in
// pairs: ErrPortHeld once when the port is found held (not on every
// retry), nil when the Announce gets the port, and nil when it returns
// while off, whether its context ended or a later open failed otherwise.
func TestResponderOffEndsWithAnnounce(t *testing.T) {
	n := newFakeNet()
	b := n.host("B", wifi(5, "192.168.1.20"))
	inUse := &net.OpError{Op: "listen", Net: "udp4", Err: os.NewSyscallError("bind", syscall.EADDRINUSE)}
	var mu sync.Mutex
	var calls []string
	record := func(off error) {
		mu.Lock()
		defer mu.Unlock()
		s := "on"
		if off != nil {
			s = "off"
		}
		calls = append(calls, s)
	}
	got := func() []string { mu.Lock(); defer mu.Unlock(); return append([]string(nil), calls...) }

	// The context ends while the port is held.
	b.setGroupErr(inUse)
	d := newDriver(Config{Table: b.table, Open: b.group(), Timing: fastTiming(), Responder: record})
	stop := run(t, func(ctx context.Context) error { return d.Announce(ctx, "peerB", svcType, 1) })
	time.Sleep(5 * fastTiming().Poll) // several retries
	if err := stop(); err != nil {
		t.Fatal(err)
	}
	if c := got(); !slices.Equal(c, []string{"off", "on"}) {
		t.Fatalf("calls %v, want [off on]", c)
	}

	// A later open fails with another error: Announce returns it, and the
	// responder is no longer off.
	calls = nil
	opens := 0
	open := func() (PacketConn, error) {
		mu.Lock()
		defer mu.Unlock()
		if opens++; opens == 1 {
			return nil, inUse
		}
		return nil, errors.New("socket: too many open files")
	}
	d = newDriver(Config{Table: b.table, Open: open, Timing: fastTiming(), Responder: record})
	if err := d.Announce(context.Background(), "peerB", svcType, 1); err == nil || !strings.Contains(err.Error(), "too many open files") {
		t.Fatalf("Announce: %v", err)
	}
	if c := got(); !slices.Equal(c, []string{"off", "on"}) {
		t.Fatalf("calls %v, want [off on]", c)
	}

	// An Announce that answers from the start never reports.
	calls = nil
	b.setGroupErr(nil)
	d = newDriver(Config{Table: b.table, Open: b.group(), Timing: fastTiming(), Responder: record})
	stop = run(t, func(ctx context.Context) error { return d.Announce(ctx, "peerB", svcType, 1) })
	time.Sleep(3 * fastTiming().Poll)
	_ = stop()
	if c := got(); len(c) != 0 {
		t.Fatalf("calls %v for a responder that was never off", c)
	}
}

// Browse-only on a lossy network, on the production timing with a second
// shrunk to 20 ms (so the PTR query backoff reaches 60 units,
// far past a legacy TTL, as it does on a phone): legacy answers carry TTLs
// of at most 10, so each record is asked for again at 80, 85, 90 and 95%
// of its life (RFC 6762 §5.2), and one lost query or answer never loses
// the peer.
func TestBrowseOnlyLossy(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	b.setGroupErr(&net.OpError{Op: "listen", Net: "udp4", Err: os.NewSyscallError("bind", syscall.EADDRINUSE)})
	var mu sync.Mutex
	count, dropped := 0, 0
	n.edit = func(_ *fakeHost, _ *net.UDPAddr, p []byte) []byte {
		mu.Lock()
		defer mu.Unlock()
		if count++; count%20 == 0 {
			dropped++
			return nil
		}
		return p
	}
	tm := scaledTiming(20 * time.Millisecond) // a legacy TTL of 10 lives 200 ms
	// Three peers, for three times the refreshes (and the drops).
	peers := map[string]*fakeHost{"peerA": a, "peerC": n.host("C", wifi(2, "192.168.1.30")), "peerD": n.host("D", wifi(4, "192.168.1.40"))}
	for id, h := range peers {
		d := newDriver(Config{Table: h.table, Open: h.group(), Timing: tm})
		run(t, func(ctx context.Context) error { return d.Announce(ctx, id, svcType, 4242) })
	}
	bd := newDriver(Config{Table: b.table, Open: b.group(), OpenEphemeral: b.ephemeral(), Timing: tm})
	var w watch
	run(t, func(ctx context.Context) error { return bd.Browse(ctx, svcType, w.found, w.lost) })
	waitFor(t, "found", 3*time.Second, func() bool {
		return w.has("found peerA 192.168.1.10:4242") && w.has("found peerC 192.168.1.30:4242") && w.has("found peerD 192.168.1.40:4242")
	})
	time.Sleep(4 * time.Second) // twenty legacy lifetimes
	mu.Lock()
	d, all := dropped, count
	mu.Unlock()
	if d < 10 {
		t.Fatalf("only %d packets dropped", d)
	}
	lost := 0
	for _, e := range w.all() {
		if strings.HasPrefix(e, "lost ") {
			lost++
		}
	}
	if lost != 0 {
		t.Fatalf("lost %d times with %d of %d packets dropped: %v", lost, d, all, w.all())
	}
}

// A peer lost by expiry is looked for again at once: the PTR query
// backoff starts over from QueryMin.
func TestBrowseBackoffResetsOnLost(t *testing.T) {
	n := newFakeNet()
	c := n.host("C", wifi(2, "192.168.1.30"))
	b := n.host("B", wifi(5, "192.168.1.20"))
	s := newService("peerC", svcType, 999)
	pkt, err := response(s.all([]net.IP{net.ParseIP("192.168.1.30")}, 30), nil) // 300 ms
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var lostAt time.Time
	var w watch
	run(t, func(ctx context.Context) error {
		return b.driver(nil).Browse(ctx, svcType, w.found, func(p string) {
			mu.Lock()
			lostAt = time.Now()
			mu.Unlock()
			w.lost(p)
		})
	})
	time.Sleep(10 * time.Millisecond)
	raw := c.open(Port)
	cIf, _ := c.iface(2)
	if err := raw.WriteTo(pkt, cIf.Iface, GroupAddr()); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "lost", 2*time.Second, func() bool { return w.has("lost peerC") })
	mu.Lock()
	at := lostAt
	mu.Unlock()
	time.Sleep(200 * time.Millisecond)
	qs := n.sentBy("B", func(s sent) bool {
		return !s.msg.Response && s.msg.Question[0].Qtype == dns.TypePTR && s.at.After(at)
	})
	// Before the lost the backoff is at QueryMax (160 ms); a reset makes
	// the next query immediate and the one after it QueryMin (20 ms) later.
	// Half of QueryMax separates the two and leaves runner lateness room.
	tm := fastTiming()
	if len(qs) == 0 || qs[0].at.Sub(at) > tm.QueryMax/2 {
		var gap time.Duration
		if len(qs) > 0 {
			gap = qs[0].at.Sub(at)
		}
		t.Fatalf("first PTR query %v after the lost (%d queries), want within %v", gap, len(qs), tm.QueryMax/2)
	}
	if len(qs) < 2 || qs[1].at.Sub(qs[0].at) >= tm.QueryMax/2 {
		t.Fatalf("PTR queries after the lost %v: backoff not reset", len(qs))
	}
}

// sendConn is a fake socket whose sends fail on the interface indexes in
// failOn (changeable while it runs).
type sendConn struct {
	*fakeConn
	mu     sync.Mutex
	failOn map[int]bool
}

func (c *sendConn) WriteTo(b []byte, ifi Iface, dst *net.UDPAddr) error {
	c.mu.Lock()
	fail := c.failOn[ifi.Index]
	c.mu.Unlock()
	if fail {
		return os.NewSyscallError("sendmsg", syscall.ENETUNREACH)
	}
	return c.fakeConn.WriteTo(b, ifi, dst)
}

func (c *sendConn) fail(idx ...int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.failOn = map[int]bool{}
	for _, i := range idx {
		c.failOn[i] = true
	}
}

// One interface (p2p0) failing every send while another works does not
// stop discovery: it is logged once for that interface and error, not
// reported through Config.Error (driverError). Sends failing on every
// interface stop it, and are reported.
func TestOneInterfaceFailingIsLoggedOnce(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"), fakeIface{iface(9, "p2p0", "192.168.49.1"), "direct"})
	var mu sync.Mutex
	var logs, errs []string
	var conns []*sendConn
	cfg := Config{
		Table:  a.table,
		Timing: fastTiming(),
		Open: func() (PacketConn, error) {
			mu.Lock()
			defer mu.Unlock()
			c := &sendConn{fakeConn: a.open(Port), failOn: map[int]bool{9: true}}
			conns = append(conns, c)
			return c, nil
		},
		Logf: func(format string, args ...any) {
			mu.Lock()
			logs = append(logs, fmt.Sprintf(format, args...))
			mu.Unlock()
		},
		Error: func(err error) {
			mu.Lock()
			errs = append(errs, err.Error())
			mu.Unlock()
		},
	}
	count := func(sub string) (nl, ne int) {
		mu.Lock()
		defer mu.Unlock()
		for _, l := range logs {
			if strings.Contains(l, sub) {
				nl++
			}
		}
		for _, e := range errs {
			if strings.Contains(e, sub) {
				ne++
			}
		}
		return nl, ne
	}
	d := newDriver(cfg)
	run(t, func(ctx context.Context) error { return d.Announce(ctx, "peerA", svcType, 4242) })
	var w watch
	run(t, func(ctx context.Context) error { return d.Browse(ctx, svcType, w.found, w.lost) })
	time.Sleep(400 * time.Millisecond) // announcements, queries, answers on both
	if nl, ne := count("p2p0"); nl != 2 || ne != 0 {
		// One line per socket (the responder's and the browser's).
		t.Fatalf("p2p0 failing: %d log lines, %d errors; want 2 and 0: %v %v", nl, ne, logs, errs)
	}
	if len(n.sentBy("A", func(s sent) bool { return s.link == "lan" })) == 0 {
		t.Fatal("nothing sent on wlan0")
	}

	// Every interface fails (the browser's queries go on): discovery is
	// stopped, and that is reported, still logged once per socket.
	mu.Lock()
	for _, c := range conns {
		c.fail(3, 9)
	}
	mu.Unlock()
	waitFor(t, "the failure reported", time.Second, func() bool { _, ne := count("wlan0"); return ne > 0 })
	time.Sleep(200 * time.Millisecond)
	nl, _ := count("wlan0")
	if nl < 1 || nl > 2 {
		t.Fatalf("wlan0: %d log lines for one error text on two sockets", nl)
	}

	// wlan0 works again, then fails again: logged again (a success ends
	// the failure), and reported only once it fails with p2p0 again.
	mu.Lock()
	for _, c := range conns {
		c.fail(9)
	}
	mu.Unlock()
	time.Sleep(300 * time.Millisecond)
	_, ne := count("wlan0")
	mu.Lock()
	for _, c := range conns {
		c.fail(3, 9)
	}
	mu.Unlock()
	waitFor(t, "logged again", time.Second, func() bool { n, _ := count("wlan0"); return n > nl })
	waitFor(t, "reported again", time.Second, func() bool { _, e := count("wlan0"); return e > ne })
}

// A change that leaves a socket no interface joined (the only one went,
// the new one refuses the join) stops discovery: reported.
func TestNoInterfaceLeftIsReported(t *testing.T) {
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	var mu sync.Mutex
	var errs []string
	d := newDriver(Config{
		Table:  a.table,
		Timing: fastTiming(),
		Open: func() (PacketConn, error) {
			return &joinConn{fakeConn: a.open(Port), joinErr: map[int]error{7: os.NewSyscallError("setsockopt", syscall.ENODEV)}}, nil
		},
		Error: func(err error) { mu.Lock(); errs = append(errs, err.Error()); mu.Unlock() },
	})
	var w watch
	run(t, func(ctx context.Context) error { return d.Browse(ctx, svcType, w.found, w.lost) })
	time.Sleep(50 * time.Millisecond)
	a.setIfaces(fakeIface{iface(7, "eth1", "10.0.0.10"), "wired"})
	waitFor(t, "the failure reported", time.Second, func() bool {
		mu.Lock()
		defer mu.Unlock()
		return slices.ContainsFunc(errs, func(e string) bool { return strings.Contains(e, "join eth1 (#7)") })
	})
}

// logBook collects a driver's log lines and reported errors.
type logBook struct {
	mu         sync.Mutex
	logs, errs []string
}

func (b *logBook) logf(format string, args ...any) {
	b.mu.Lock()
	b.logs = append(b.logs, fmt.Sprintf(format, args...))
	b.mu.Unlock()
}

func (b *logBook) err(err error) {
	b.mu.Lock()
	b.errs = append(b.errs, err.Error())
	b.mu.Unlock()
}

// count is the number of log lines and of errors that contain sub.
func (b *logBook) count(sub string) (nl, ne int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, l := range b.logs {
		if strings.Contains(l, sub) {
			nl++
		}
	}
	for _, e := range b.errs {
		if strings.Contains(e, sub) {
			ne++
		}
	}
	return nl, ne
}

// A failure that repeats on every Poll is logged once per text, not once
// per Poll: no interface left joined (still reported through Config.Error
// on every Poll, so driverError comes back after a clear), and, while
// browsing only, port 5353 tried again with a socket that joins nothing
// and carries an option warning. Announce waiting for the held port logs
// nothing per retry.
func TestRepeatedFailuresLoggedOnce(t *testing.T) {
	const polls = 12
	enodev := os.NewSyscallError("setsockopt", syscall.ENODEV)

	// No interface left joined: the only one went, the new one refuses.
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	var la logBook
	d := newDriver(Config{
		Table:  a.table,
		Timing: fastTiming(),
		Open: func() (PacketConn, error) {
			return &joinConn{fakeConn: a.open(Port), joinErr: map[int]error{7: enodev}}, nil
		},
		Logf:  la.logf,
		Error: la.err,
	})
	run(t, func(ctx context.Context) error {
		return d.Browse(ctx, svcType, func(string, []string) {}, func(string) {})
	})
	time.Sleep(50 * time.Millisecond)
	a.setIfaces(fakeIface{iface(7, "eth1", "10.0.0.10"), "wired"})
	time.Sleep(polls * fastTiming().Poll)
	if nl, ne := la.count("join eth1 (#7)"); nl > 2 || ne < 2 {
		t.Fatalf("no interface left over %d polls: %d log lines (want at most 2), %d errors (want one per poll): %v",
			polls, nl, ne, la.logs)
	}

	// Browsing only; port 5353 then opens, but its socket joins nothing.
	b := n.host("B", wifi(5, "192.168.1.20"))
	inUse := &net.OpError{Op: "listen", Net: "udp4", Err: os.NewSyscallError("bind", syscall.EADDRINUSE)}
	var mu sync.Mutex
	held := true
	var lb logBook
	d = newDriver(Config{
		Table:         b.table,
		Timing:        fastTiming(),
		OpenEphemeral: b.ephemeral(),
		Open: func() (PacketConn, error) {
			mu.Lock()
			defer mu.Unlock()
			if held {
				return nil, inUse
			}
			return &joinConn{fakeConn: b.open(Port), joinErr: map[int]error{5: enodev}, warn: errors.New("multicast TTL 255: no")}, nil
		},
		Logf:  lb.logf,
		Error: lb.err,
	})
	stopAnn := run(t, func(ctx context.Context) error { return d.Announce(ctx, "peerB", svcType, 1) })
	run(t, func(ctx context.Context) error {
		return d.Browse(ctx, svcType, func(string, []string) {}, func(string) {})
	})
	time.Sleep(polls * fastTiming().Poll)
	lb.mu.Lock()
	heldLogs := append([]string(nil), lb.logs...)
	lb.mu.Unlock()
	if len(heldLogs) != 1 || !strings.Contains(heldLogs[0], "browsing from an ephemeral port") {
		t.Fatalf("port held over %d polls: log %v, want the one browse-only line", polls, heldLogs)
	}
	if err := stopAnn(); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	held = false
	mu.Unlock()
	time.Sleep(polls * fastTiming().Poll)
	// Each once: the try that failed, the interface's join, the option.
	for _, sub := range []string{"port 5353 again: join wlan0 (#5)", "mdns: join wlan0 (#5)", "multicast TTL 255"} {
		if nl, _ := lb.count(sub); nl != 1 {
			t.Fatalf("%q: %d log lines over %d polls, want 1: %v", sub, nl, polls, lb.logs)
		}
	}
	if s := d.cfg.Stats.BrowseOnly(); s != 1 {
		t.Fatalf("BrowseOnly %d", s)
	}
}

// The "no interface joined" line is logged once per text while the
// failure lasts, and again when it comes back after a poll without one:
// a spell with no usable interface at all (no join failed) ends it, as a
// joined interface does.
func TestNoInterfaceLoggedAgainAfterCleanPoll(t *testing.T) {
	enodev := os.NewSyscallError("setsockopt", syscall.ENODEV)
	n := newFakeNet()
	a := n.host("A", wifi(3, "192.168.1.10"))
	var lb logBook
	d := newDriver(Config{
		Table:  a.table,
		Timing: fastTiming(),
		Open: func() (PacketConn, error) {
			return &joinConn{fakeConn: a.open(Port), joinErr: map[int]error{7: enodev}}, nil
		},
		Logf:  lb.logf,
		Error: lb.err,
	})
	run(t, func(ctx context.Context) error {
		return d.Browse(ctx, svcType, func(string, []string) {}, func(string) {})
	})
	time.Sleep(50 * time.Millisecond)
	const line = "no interface joined: join eth1 (#7)"
	eth1 := fakeIface{iface(7, "eth1", "10.0.0.10"), "wired"}
	a.setIfaces(eth1)
	waitFor(t, "the failure logged", time.Second, func() bool { nl, _ := lb.count(line); return nl == 1 })
	a.setIfaces() // no usable interface: nothing fails to join
	time.Sleep(4 * fastTiming().Poll)
	if nl, _ := lb.count(line); nl != 1 {
		t.Fatalf("%d log lines before the failure came back, want 1: %v", nl, lb.logs)
	}
	a.setIfaces(eth1)
	waitFor(t, "the failure logged again", time.Second, func() bool { nl, _ := lb.count(line); return nl == 2 })
	time.Sleep(4 * fastTiming().Poll)
	if nl, _ := lb.count(line); nl != 2 {
		t.Fatalf("%d log lines, want 2 (once per spell): %v", nl, lb.logs)
	}
}
