package mdns

import (
	"context"
	"errors"
	"fmt"
	"net"
	"syscall"
	"time"

	"github.com/miekg/dns"
)

// ErrPortHeld is what Config.Responder gets while Announce cannot bind
// port 5353: another mDNS responder holds it without sharing it.
var ErrPortHeld = errors.New("responder off: port 5353 is held by another mDNS responder")

func (d *Driver) responder(off error) {
	if d.cfg.Responder != nil {
		d.cfg.Responder(off)
	}
}

// legacyTTL caps the TTL of a unicast answer to a legacy (non-5353)
// query (RFC 6762 §6.7).
const legacyTTL = 10

// Announce publishes "<peerId>.<serviceType>.local." with an SRV record to
// port on the host name HostFQDN(peerId), an empty TXT and the A records
// of each interface, until ctx is done. It announces three times on start
// and whenever the interfaces change, answers queries, and sends a goodbye
// (TTL 0) for every record when it stops or an interface goes away.
//
// When port 5353 is held by a responder that does not share it
// (EADDRINUSE), Announce runs without a responder: it reports that through
// Config.Responder, tries the port again every Poll, and returns only when
// ctx is done, so the session (and its browse-only browser) goes on.
func (d *Driver) Announce(ctx context.Context, peerId, serviceType string, port int) error {
	s := newService(peerId, serviceType, port)
	c, set, err := d.open()
	for errors.Is(err, syscall.EADDRINUSE) {
		d.responder(ErrPortHeld)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(d.cfg.Timing.Poll):
		}
		c, set, err = d.open()
	}
	if err != nil {
		return err
	}
	d.responder(nil)
	d.addOwnInstance(s)
	defer d.removeOwnInstance(s)
	pkts := make(chan packet, 16)
	r := startReader(c, pkts)
	defer r.stop()

	t := d.cfg.Timing
	ttl := t.TTL
	left := len(t.AnnounceGaps) + 1
	next := time.Now()
	announce := func() {
		for _, f := range set.list() {
			b, err := response(s.all(f.IPv4, ttl), nil)
			if err != nil {
				d.fail(fmt.Errorf("announcement of %s on %s: %w", s.instance, f.Name, err))
				continue
			}
			_ = d.send(c, b, []Iface{f}, GroupAddr())
		}
	}
	goodbye := func(ifaces []Iface) {
		for _, f := range ifaces {
			b, err := response(s.all(f.IPv4, 0), nil)
			if err != nil {
				d.fail(fmt.Errorf("goodbye of %s on %s: %w", s.instance, f.Name, err))
				continue
			}
			_ = d.send(c, b, []Iface{f}, GroupAddr())
		}
	}

	tick := time.NewTicker(t.Tick)
	defer tick.Stop()
	poll := time.NewTicker(t.Poll)
	defer poll.Stop()
	for {
		select {
		case <-ctx.Done():
			goodbye(set.list())
			return nil
		case err := <-r.err:
			goodbye(set.list())
			return err
		case p := <-pkts:
			d.answer(c, set, s, p)
		case now := <-tick.C:
			if left > 0 && !now.Before(next) {
				announce()
				gap := len(t.AnnounceGaps) + 1 - left
				left--
				if left > 0 {
					next = now.Add(t.AnnounceGaps[gap])
				}
			}
		case <-poll.C:
			gone, fresh := d.poll(c, set)
			if len(gone) > 0 {
				goodbye(gone)
			}
			if len(fresh) > 0 || len(gone) > 0 {
				left = len(t.AnnounceGaps) + 1
				next = time.Now()
			}
		}
	}
}

// answer replies to one query for our records.
func (d *Driver) answer(c PacketConn, set *ifaceSet, s service, p packet) {
	m := &dns.Msg{}
	if m.Unpack(p.b) != nil || m.Response || len(m.Question) == 0 {
		return
	}
	if set.isOwn(p.src) && d.isOwnQuery(m.Id) {
		return // our own browser's query, looped back
	}
	ifaces := set.list()
	arrival, known := set.byIndex[p.ifIndex]
	if known {
		ifaces = []Iface{arrival}
	}
	legacy := p.src != nil && p.src.Port != Port
	if legacy && (!known || !arrival.OnLink(p.src.IP)) {
		// A unicast answer goes only to an asker on the link the query
		// came in on (RFC 6762 §11): anything else could be a spoofed
		// source that turns us into a reflector.
		return
	}
	for _, f := range ifaces {
		ttl := d.cfg.Timing.TTL
		if legacy && ttl > legacyTTL {
			ttl = legacyTTL
		}
		ans, extra := s.answers(m, f.IPv4, ttl)
		if len(ans) == 0 {
			return
		}
		out := &dns.Msg{}
		out.Response = true
		out.Authoritative = true
		out.Answer = ans
		out.Extra = extra
		dst := GroupAddr()
		if legacy {
			out.Id = m.Id
			out.Question = m.Question
			dst = p.src
		}
		b, err := out.Pack()
		if err != nil {
			d.fail(fmt.Errorf("answer for %s on %s: %w", s.instance, f.Name, err))
			continue
		}
		_ = d.send(c, b, []Iface{f}, dst)
	}
}

// answers returns the records the questions ask for, and the additional
// records that complete them, minus the known answers the query carries.
func (s service) answers(m *dns.Msg, ips []net.IP, ttl uint32) (ans, extra []dns.RR) {
	var wantPTR, wantSRV, wantTXT, wantA bool
	for _, q := range m.Question {
		if c := q.Qclass &^ unicastQU; c != dns.ClassINET && c != dns.ClassANY {
			continue
		}
		any := q.Qtype == dns.TypeANY
		switch {
		case sameName(q.Name, s.svc) && (q.Qtype == dns.TypePTR || any):
			wantPTR = true
		case sameName(q.Name, s.instance):
			wantSRV = wantSRV || q.Qtype == dns.TypeSRV || any
			wantTXT = wantTXT || q.Qtype == dns.TypeTXT || any
		case sameName(q.Name, s.host) && (q.Qtype == dns.TypeA || any):
			wantA = true
		}
	}
	// Known-answer suppression (§7.1): a PTR the asker already holds with
	// at least half its TTL left is not repeated.
	if wantPTR {
		for _, rr := range m.Answer {
			if ptr, ok := rr.(*dns.PTR); ok && sameName(ptr.Hdr.Name, s.svc) &&
				sameName(ptr.Ptr, s.instance) && ptr.Hdr.Ttl >= ttl/2 {
				wantPTR = false
			}
		}
	}
	if wantPTR {
		ans = append(ans, s.ptr(ttl))
		extra = append(extra, s.srv(ttl), s.txt(ttl))
		extra = append(extra, s.a(ips, ttl)...)
	}
	if wantSRV {
		ans = append(ans, s.srv(ttl))
	}
	if wantTXT {
		ans = append(ans, s.txt(ttl))
	}
	if wantA {
		ans = append(ans, s.a(ips, ttl)...)
	}
	if !wantPTR && wantSRV && !wantA {
		extra = append(extra, s.a(ips, ttl)...)
	}
	return ans, extra
}
