package mdns

import (
	"context"
	"net"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/miekg/dns"
)

// cached is one record the browser holds, with its expiry and the time of
// its refresh query (80% of the TTL).
type cached struct {
	name      string // owner name as received
	expires   time.Time
	refreshAt time.Time
	refreshed bool
}

type srvRec struct {
	cached
	target string
	port   int
}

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
// The browser queries with backoff (1 s doubling to 60 s), refreshes each
// record at 80% of its TTL, and resolves an incomplete instance with a QU
// query from an ephemeral socket.
func (d *Driver) Browse(ctx context.Context, serviceType string, found func(peerId string, addrs []string), lost func(peerId string)) error {
	c, set, err := d.open()
	if err != nil {
		return err
	}
	pkts := make(chan packet, 32)
	r := startReader(c, false, pkts)
	defer r.stop()
	var eph PacketConn
	var ephErr <-chan error
	if d.cfg.OpenEphemeral != nil {
		if e, err := d.cfg.OpenEphemeral(); err != nil {
			d.logf("mdns: ephemeral socket: %v (no QU queries)", err)
		} else {
			eph = e
			er := startReader(e, true, pkts)
			defer er.stop()
			ephErr = er.err
		}
	}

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
	ask := func(conn PacketConn, name string, qt uint16, qu bool) {
		if conn == nil {
			return
		}
		b, err := query(d.newQueryID(), name, qt, qu)
		if err == nil {
			_ = d.send(conn, b, set.list(), GroupAddr())
		}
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
		case err := <-ephErr:
			d.logf("mdns: ephemeral socket: %v", err)
			ephErr, eph = nil, nil
		case p := <-pkts:
			if !set.isOwn(p.src) {
				d.cfg.Stats.rxFromOthers.Add(1)
			}
			if d.take(st, p, time.Now()) {
				d.reconcile(st, found, lost)
			}
		case now := <-tick.C:
			if st.expire(now) {
				d.reconcile(st, found, lost)
			}
			if !now.Before(nextQuery) {
				ask(c, st.svc, dns.TypePTR, false)
				nextQuery = now.Add(backoff)
				backoff = min(backoff*2, t.QueryMax)
			}
			for _, q := range st.refreshes(now) {
				ask(c, q.name, q.qtype, false)
			}
			for _, q := range st.incomplete(now, t.Resolve) {
				ask(eph, q.name, q.qtype, true)
			}
		case <-poll.C:
			gone, fresh := d.poll(c, set)
			if len(gone) > 0 || len(fresh) > 0 {
				// A new network: browse it from the start.
				backoff = t.QueryMin
				nextQuery = time.Now()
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
		life := time.Duration(ttl) * unit
		c.name = name
		c.expires = now.Add(life)
		c.refreshAt = now.Add(life * 8 / 10)
		c.refreshed = false
	}
	changed := false
	flushed := map[string]bool{}
	rrs := append(append(append([]dns.RR(nil), m.Answer...), m.Ns...), m.Extra...)
	for _, rr := range rrs {
		h := rr.Header()
		if c := h.Class &^ cacheFlush; c != dns.ClassINET {
			continue
		}
		name := strings.ToLower(h.Name)
		switch v := rr.(type) {
		case *dns.PTR:
			if !sameName(h.Name, st.svc) || d.isOwnInstance(v.Ptr) {
				continue
			}
			inst := strings.ToLower(v.Ptr)
			if h.Ttl == 0 {
				if _, ok := st.ptrs[inst]; ok {
					delete(st.ptrs, inst)
					changed = true
				}
				continue
			}
			c := st.ptrs[inst]
			if c == nil {
				c = &cached{}
				st.ptrs[inst] = c
				changed = true
			}
			hold(c, v.Ptr, h.Ttl)
		case *dns.SRV:
			if !strings.HasSuffix(name, "."+strings.ToLower(st.svc)) || d.isOwnInstance(h.Name) {
				continue
			}
			if h.Ttl == 0 {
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
			hold(&s.cached, h.Name, h.Ttl)
		case *dns.A:
			ip4 := v.A.To4()
			if ip4 == nil {
				continue
			}
			ips := st.as[name]
			if h.Class&cacheFlush != 0 && !flushed[name] {
				// A unique record set replaces what we held for the
				// name (RFC 6762 §10.2; held for 1 s there, dropped here:
				// the set arrives in one packet).
				flushed[name] = true
				for ip := range ips {
					if !packetHasA(rrs, h.Name, ip) {
						delete(ips, ip)
						changed = true
					}
				}
			}
			if h.Ttl == 0 {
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
				c = &cached{}
				ips[ip4.String()] = c
				changed = true
			}
			hold(c, h.Name, h.Ttl)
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
	return changed
}

type question struct {
	name  string
	qtype uint16
}

// refreshes returns the records due for their 80% refresh query, once each.
func (st *browseState) refreshes(now time.Time) []question {
	var out []question
	due := func(c *cached) bool {
		if c.refreshed || now.Before(c.refreshAt) {
			return false
		}
		c.refreshed = true
		return true
	}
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

// incomplete returns QU queries for instances whose SRV or A is missing,
// at most one per name per gap.
func (st *browseState) incomplete(now time.Time, gap time.Duration) []question {
	var out []question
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
// are no longer complete.
func (d *Driver) reconcile(st *browseState, found func(string, []string), lost func(string)) {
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
		}
	}
}
