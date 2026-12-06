package mdns

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"net"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/miekg/dns"
)

// cached is one record the browser holds, with its expiry and its
// refresh queries.
type cached struct {
	name    string // owner name as received
	expires time.Time
	// held is when the record was last received, life its TTL then, and
	// jitter this hold's 0-2% of life added to each refresh time; asked
	// counts the refresh queries sent since (refreshAt).
	held   time.Time
	life   time.Duration
	jitter time.Duration
	asked  int
	// PTR only: the source address that first sent it, and when.
	from  string
	since time.Time
}

type srvRec struct {
	cached
	target string
	port   int
}

// Bounds on what a browser holds, whatever the LAN sends: a received TTL
// is cut to MaxTTL (RFC 6762's longest recommended, 75 min); at most
// MaxInstances instances are held, a newcomer past it evicting an instance
// that never resolved, else the one closest to expiry; one source address
// holds at most MaxPerSource of them; a host keeps MaxAddrsPerHost
// addresses. What is refused or evicted is counted in Stats.Dropped.
const (
	MaxTTL          = 4500
	MaxInstances    = 64
	MaxAddrsPerHost = 8
	// MaxPerSource is how many instances one source address may hold.
	MaxPerSource = 8
)

type browseState struct {
	svc      string
	ptrs     map[string]*cached            // lowercased instance → PTR
	srvs     map[string]*srvRec            // lowercased instance → SRV
	as       map[string]map[string]*cached // lowercased host → IPv4 → A
	reported map[string]string             // peerId → its addresses, as reported
	resolved map[string]time.Time          // lowercased name → last QU query
}

// Browse watches for instances of serviceType until ctx is done. found gets
// a peer once its PTR, SRV and A records are all held, and again when its
// addresses change; lost gets it on a goodbye or when a record expires.
// The browser queries with backoff (1 s doubling to 60 s, from 1 s again
// when a peer is lost), asks for each record again at 80, 85, 90 and 95%
// of its TTL, and asks for the SRV or A an incomplete instance lacks. Every query goes from the group socket (port 5353), so
// the answers come back by multicast with their full TTL.
//
// When port 5353 is held by a responder that does not share it
// (EADDRINUSE: Android 12-13's mdnsd binds it with SO_REUSEPORT only), the
// browser runs browse-only from an ephemeral socket (Config.OpenEphemeral):
// its queries are legacy ones (RFC 6762 §6.7), answered by unicast to that
// socket with TTLs of at most 10 s, which the refreshes renew. It tries
// port 5353 again every Poll and moves back to it once it is free. Peers
// found so dial this device, and the far side learns its address from the
// connection, so one-way discovery still pairs the two.
func (d *Driver) Browse(ctx context.Context, serviceType string, found func(peerId string, addrs []string), lost func(peerId string)) error {
	c, set, err := d.open(nil)
	jc := c // the socket whose memberships follow the table
	legacy := false
	if errors.Is(err, syscall.EADDRINUSE) && d.cfg.OpenEphemeral != nil {
		d.logf("mdns: port 5353 is held by another mDNS responder: browsing from an ephemeral port")
		c, set, err = d.openLegacy()
		jc, legacy = noGroup{c}, err == nil
	}
	if err != nil {
		return err
	}
	if legacy {
		d.cfg.Stats.browseOnly.Add(1)
	}
	defer func() {
		if legacy {
			d.cfg.Stats.browseOnly.Add(-1)
		}
	}()
	pkts := make(chan packet, 32)
	r := startReader(c, pkts)
	defer func() { r.stop() }()

	t := d.cfg.Timing
	st := &browseState{
		svc:      serviceFQDN(serviceType),
		ptrs:     map[string]*cached{},
		srvs:     map[string]*srvRec{},
		as:       map[string]map[string]*cached{},
		reported: map[string]string{},
		resolved: map[string]time.Time{},
	}
	backoff := t.QueryMin
	nextQuery := time.Now()
	ask := func(name string, qt uint16) {
		b, err := query(d.newQueryID(), name, qt)
		if err != nil {
			d.fail(fmt.Errorf("query for %s: %w", name, err))
			return
		}
		_ = d.send(c, set, b, set.list(), GroupAddr())
	}
	// restart looks for peers from the start: a new network, a peer lost,
	// or the group socket back.
	restart := func() {
		backoff = t.QueryMin
		nextQuery = time.Now()
	}
	// regroup tries port 5353 again while browsing only, and moves back to
	// the group socket once it is free, keeping what is held. A failure
	// that repeats every Poll is logged once per text: the tries share
	// one set (pend), which logs its join failures and option warning
	// once, and regroupErr is the failure last logged.
	var pend *ifaceSet
	regroupErr := ""
	regroup := func() {
		if pend == nil {
			pend = newIfaceSet()
		}
		gc, gset, err := d.open(pend)
		if err != nil {
			if !errors.Is(err, syscall.EADDRINUSE) && err.Error() != regroupErr {
				regroupErr = err.Error()
				d.logf("mdns: port 5353 again: %v; still browsing from an ephemeral port", err)
			}
			return
		}
		pend = nil
		d.logf("mdns: port 5353 is free again: browsing from it")
		r.stop()
		c, set, jc, legacy = gc, gset, gc, false
		d.cfg.Stats.browseOnly.Add(-1)
		r = startReader(c, pkts)
		restart()
	}

	tick := time.NewTicker(t.Tick)
	defer tick.Stop()
	poll := time.NewTicker(t.Poll)
	defer poll.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case err := <-r.err:
			return err
		case p := <-pkts:
			if !set.isOwn(p.src) {
				d.cfg.Stats.rxFromOthers.Add(1)
			}
			if d.take(st, p, time.Now()) && d.reconcile(st, found, lost) {
				restart()
			}
		case now := <-tick.C:
			if st.expire(now) && d.reconcile(st, found, lost) {
				restart()
			}
			if !now.Before(nextQuery) {
				ask(st.svc, dns.TypePTR)
				nextQuery = now.Add(backoff)
				backoff = min(backoff*2, t.QueryMax)
			}
			for _, q := range st.refreshes(now) {
				ask(q.name, q.qtype)
			}
			for _, q := range st.incomplete(now, t.Resolve) {
				ask(q.name, q.qtype)
			}
		case <-poll.C:
			if d.poll(jc, set).any() {
				restart() // a new network: browse it from the start
			}
			if legacy {
				regroup()
			}
		}
	}
}

// take applies one packet; it reports whether the held records changed.
func (d *Driver) take(st *browseState, p packet, now time.Time) bool {
	m := &dns.Msg{}
	if m.Unpack(p.b) != nil || !m.Response {
		return false
	}
	unit := d.cfg.Timing.TTLUnit
	hold := func(c *cached, name string, ttl uint32) {
		life := time.Duration(min(ttl, MaxTTL)) * unit
		c.name = name
		c.expires = now.Add(life)
		c.held, c.life, c.asked = now, life, 0
		c.jitter = time.Duration(rand.Int64N(int64(life)/50 + 1))
	}
	changed := false
	flushed := map[string]bool{}
	rrs := append(append(append([]dns.RR(nil), m.Answer...), m.Ns...), m.Extra...)
	// Three passes, PTR then SRV then A: an SRV is held only for an
	// instance whose PTR is held, an A only for a host a held SRV targets,
	// so nothing on the LAN can fill the cache with records nobody asked
	// for, and the caps below bound what a flood of instances can.
	for _, rr := range rrs {
		v, ok := rr.(*dns.PTR)
		if !ok || !isINET(rr) || !sameName(v.Hdr.Name, st.svc) || !st.childOfService(v.Ptr) ||
			d.isOwnInstance(v.Ptr) || d.isOwnPeer(firstLabel(v.Ptr)) || isProbeInstance(v.Ptr) {
			continue
		}
		inst := strings.ToLower(v.Ptr)
		if v.Hdr.Ttl == 0 {
			if _, ok := st.ptrs[inst]; ok {
				delete(st.ptrs, inst)
				changed = true
			}
			continue
		}
		c := st.ptrs[inst]
		if c == nil {
			from := ""
			if p.src != nil {
				from = p.src.IP.String()
			}
			if st.fromSource(from) >= MaxPerSource {
				d.cfg.Stats.dropped.Add(1) // one sender cannot take every slot
				continue
			}
			if len(st.ptrs) >= MaxInstances {
				st.evict(now, d.cfg.Timing.Resolve)
				d.cfg.Stats.dropped.Add(1)
			}
			c = &cached{from: from, since: now}
			st.ptrs[inst] = c
			changed = true
		}
		hold(c, v.Ptr, v.Hdr.Ttl)
	}
	for _, rr := range rrs {
		v, ok := rr.(*dns.SRV)
		if !ok || !isINET(rr) {
			continue
		}
		name := strings.ToLower(v.Hdr.Name)
		if _, held := st.ptrs[name]; !held || d.isOwnInstance(v.Hdr.Name) {
			continue
		}
		if v.Hdr.Ttl == 0 {
			if _, ok := st.srvs[name]; ok {
				delete(st.srvs, name)
				changed = true
			}
			continue
		}
		s := st.srvs[name]
		if s == nil {
			s = &srvRec{}
			st.srvs[name] = s
		}
		if s.target != strings.ToLower(v.Target) || s.port != int(v.Port) {
			changed = true
		}
		s.target, s.port = strings.ToLower(v.Target), int(v.Port)
		hold(&s.cached, v.Hdr.Name, v.Hdr.Ttl)
	}
	targets := st.targets()
	for _, rr := range rrs {
		v, ok := rr.(*dns.A)
		if !ok || !isINET(rr) {
			continue
		}
		name := strings.ToLower(v.Hdr.Name)
		ip4 := v.A.To4()
		if ip4 == nil || !targets[name] {
			continue
		}
		ips := st.as[name]
		if v.Hdr.Class&cacheFlush != 0 && !flushed[name] {
			// A unique record set replaces what we held for the name
			// (RFC 6762 §10.2; held for 1 s there, dropped here: the set
			// arrives in one packet).
			flushed[name] = true
			for ip := range ips {
				if !packetHasA(rrs, v.Hdr.Name, ip) {
					delete(ips, ip)
					changed = true
				}
			}
		}
		if v.Hdr.Ttl == 0 {
			if _, ok := ips[ip4.String()]; ok {
				delete(ips, ip4.String())
				changed = true
			}
			continue
		}
		if ips == nil {
			ips = map[string]*cached{}
			st.as[name] = ips
		}
		c := ips[ip4.String()]
		if c == nil {
			if len(ips) >= MaxAddrsPerHost {
				d.cfg.Stats.dropped.Add(1)
				continue
			}
			c = &cached{}
			ips[ip4.String()] = c
			changed = true
		}
		hold(c, v.Hdr.Name, v.Hdr.Ttl)
	}
	if st.prune() {
		changed = true
	}
	return changed
}

// childOfService says whether name is exactly one label under the browsed
// service, "<instance>.<service>.local.": anything else is not an
// instance of it.
func (st *browseState) childOfService(name string) bool {
	return strings.HasSuffix(strings.ToLower(dns.Fqdn(name)), "."+strings.ToLower(st.svc)) &&
		dns.CountLabel(name) == dns.CountLabel(st.svc)+1
}

// ProbePrefix starts the instance names a possibility probe registers for a
// few seconds (the Apple dns_sd driver's self-check): never a peer.
const ProbePrefix = "any-probe-"

func isProbeInstance(name string) bool {
	return strings.HasPrefix(strings.ToLower(firstLabel(name)), ProbePrefix)
}

// complete says whether an instance has its SRV and an A for its target.
func (st *browseState) complete(inst string) bool {
	s := st.srvs[inst]
	return s != nil && len(st.as[s.target]) > 0
}

// fromSource counts the instances first heard from one address.
func (st *browseState) fromSource(from string) int {
	n := 0
	for _, c := range st.ptrs {
		if c.from == from {
			n++
		}
	}
	return n
}

// evict makes room for one instance, never by refusing the newcomer: an
// instance still without SRV or A after the resolve gap goes first (the
// oldest), else the one closest to expiry.
func (st *browseState) evict(now time.Time, gap time.Duration) {
	victim := ""
	var at time.Time
	for inst, c := range st.ptrs {
		if !st.complete(inst) && now.Sub(c.since) >= gap && (victim == "" || c.since.Before(at)) {
			victim, at = inst, c.since
		}
	}
	if victim == "" {
		for inst, c := range st.ptrs {
			if victim == "" || c.expires.Before(at) {
				victim, at = inst, c.expires
			}
		}
	}
	delete(st.ptrs, victim)
}

func isINET(rr dns.RR) bool { return rr.Header().Class&^cacheFlush == dns.ClassINET }

// targets is the set of host names the held SRV records point at.
func (st *browseState) targets() map[string]bool {
	t := map[string]bool{}
	for _, s := range st.srvs {
		t[s.target] = true
	}
	return t
}

// prune drops SRV records whose PTR went and A records no SRV targets any
// more; it reports whether anything went.
func (st *browseState) prune() bool {
	changed := false
	for inst := range st.srvs {
		if _, ok := st.ptrs[inst]; !ok {
			delete(st.srvs, inst)
			changed = true
		}
	}
	targets := st.targets()
	for h := range st.as {
		if !targets[h] {
			delete(st.as, h)
			changed = true
		}
	}
	return changed
}

func packetHasA(rrs []dns.RR, name, ip string) bool {
	for _, rr := range rrs {
		if a, ok := rr.(*dns.A); ok && sameName(a.Hdr.Name, name) && a.A.String() == ip && a.Hdr.Ttl > 0 {
			return true
		}
	}
	return false
}

// expire drops expired records; it reports whether any went.
func (st *browseState) expire(now time.Time) bool {
	changed := false
	for k, c := range st.ptrs {
		if !now.Before(c.expires) {
			delete(st.ptrs, k)
			changed = true
		}
	}
	for k, s := range st.srvs {
		if !now.Before(s.expires) {
			delete(st.srvs, k)
			changed = true
		}
	}
	for h, ips := range st.as {
		for ip, c := range ips {
			if !now.Before(c.expires) {
				delete(ips, ip)
				changed = true
			}
		}
		if len(ips) == 0 {
			delete(st.as, h)
		}
	}
	return st.prune() || changed
}

type question struct {
	name  string
	qtype uint16
}

// refreshAt are the fractions of a record's life, in percent, at which
// the browser asks for it again (RFC 6762 §5.2): with legacy answers of
// at most 10 s, one lost query or answer must not lose a peer.
var refreshAt = [...]time.Duration{80, 85, 90, 95}

// due says whether a refresh query for c is due at now, and counts it:
// one query however many refresh times a late tick has passed.
func (c *cached) due(now time.Time) bool {
	n := c.asked
	for n < len(refreshAt) && !now.Before(c.held.Add(c.life*refreshAt[n]/100+c.jitter)) {
		n++
	}
	if n == c.asked {
		return false
	}
	c.asked = n
	return true
}

// refreshes returns the records due for a refresh query.
func (st *browseState) refreshes(now time.Time) []question {
	var out []question
	due := func(c *cached) bool { return c.due(now) }
	ptrDue := false
	for _, c := range st.ptrs {
		ptrDue = due(c) || ptrDue
	}
	if ptrDue {
		out = append(out, question{st.svc, dns.TypePTR}) // one query refreshes them all
	}
	for _, s := range st.srvs {
		if due(&s.cached) {
			out = append(out, question{s.name, dns.TypeSRV})
		}
	}
	for _, ips := range st.as {
		asked := false
		for _, c := range ips {
			if due(c) && !asked {
				out = append(out, question{c.name, dns.TypeA})
				asked = true
			}
		}
	}
	return out
}

// incomplete returns queries for the SRV or A an instance is missing, at
// most one per name per gap.
func (st *browseState) incomplete(now time.Time, gap time.Duration) []question {
	var out []question
	for k, last := range st.resolved {
		if now.Sub(last) >= gap {
			delete(st.resolved, k) // no longer holds a query back
		}
	}
	ask := func(name string, qt uint16) {
		k := strings.ToLower(name)
		if last, ok := st.resolved[k]; ok && now.Sub(last) < gap {
			return
		}
		st.resolved[k] = now
		out = append(out, question{name, qt})
	}
	for inst, p := range st.ptrs {
		s := st.srvs[inst]
		switch {
		case s == nil:
			ask(p.name, dns.TypeSRV)
		case len(st.as[s.target]) == 0:
			ask(s.target, dns.TypeA)
		}
	}
	return out
}

// reconcile reports peers that became complete or changed, and peers that
// are no longer complete; it says whether it reported one lost.
func (d *Driver) reconcile(st *browseState, found func(string, []string), lost func(string)) (lostAny bool) {
	complete := map[string][]string{}
	for inst, p := range st.ptrs {
		s := st.srvs[inst]
		if s == nil {
			continue
		}
		var addrs []string
		for ip := range st.as[s.target] {
			addrs = append(addrs, net.JoinHostPort(ip, strconv.Itoa(s.port)))
		}
		if len(addrs) == 0 {
			continue
		}
		slices.Sort(addrs)
		complete[firstLabel(p.name)] = addrs
	}
	for peer, addrs := range complete {
		k := strings.Join(addrs, ",")
		if st.reported[peer] == k {
			continue
		}
		st.reported[peer] = k
		found(peer, addrs)
	}
	for peer := range st.reported {
		if _, ok := complete[peer]; !ok {
			delete(st.reported, peer)
			lost(peer)
			lostAny = true
		}
	}
	return lostAny
}
