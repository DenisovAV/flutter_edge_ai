package mdns

import (
	"errors"
	"fmt"
	"math/rand/v2"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// Timing holds the protocol's intervals; tests shrink them.
type Timing struct {
	// AnnounceGaps separate the announcements sent on start and on an
	// interface change: {1 s, 2 s} sends three (RFC 6762 §8.3).
	AnnounceGaps []time.Duration
	// QueryMin and QueryMax bound the browser's PTR query backoff: 1 s,
	// doubling to 60 s.
	QueryMin, QueryMax time.Duration
	// Poll is how often the interface table is re-read.
	Poll time.Duration
	// TTL of every record we announce, in TTL units.
	TTL uint32
	// TTLUnit is the length of one TTL unit: a second, except in tests.
	TTLUnit time.Duration
	// Tick paces the housekeeping (announcements, expiry, refresh, queries).
	Tick time.Duration
	// Resolve is the least gap between two QU queries for one incomplete
	// instance.
	Resolve time.Duration
}

// DefaultTiming is the production timing.
func DefaultTiming() Timing {
	return Timing{
		AnnounceGaps: []time.Duration{time.Second, 2 * time.Second},
		QueryMin:     time.Second,
		QueryMax:     60 * time.Second,
		Poll:         5 * time.Second,
		TTL:          120,
		TTLUnit:      time.Second,
		Tick:         250 * time.Millisecond,
		Resolve:      time.Second,
	}
}

// Stats counts what reaches the browser.
type Stats struct {
	rxFromOthers atomic.Int64
	dropped      atomic.Int64
	browseOnly   atomic.Int64
}

// BrowseOnly is the number of browsers running browse-only, from an
// ephemeral port, because port 5353 is held: they hear only the unicast
// answers to their own queries, never multicast.
func (s *Stats) BrowseOnly() int64 { return s.browseOnly.Load() }

// Dropped is the number of records the browsers refused for their caps
// (MaxInstances, MaxAddrsPerHost).
func (s *Stats) Dropped() int64 { return s.dropped.Load() }

// RxFromOthers is the number of mDNS packets the browsers received from a
// source address that is not one of this device's.
func (s *Stats) RxFromOthers() int64 { return s.rxFromOthers.Load() }

// Config wires a Driver to its platform.
type Config struct {
	// Table reads the interface table (getifaddrs on Android).
	Table func() ([]Iface, error)
	// Open opens the group socket. OpenEphemeral opens the socket of
	// browse-only mode, used when the group socket's port is held
	// (EADDRINUSE); nil: Browse fails then.
	Open, OpenEphemeral Opener
	Timing              Timing
	// Stats, when set, receives the browsers' counters.
	Stats *Stats
	// Logf, when set, receives one line per notable event.
	Logf func(format string, args ...any)
	// Error, when set, receives the failures that stop discovery while
	// Browse and Announce run: a send that fails on every interface of
	// its socket, a packet it cannot build, no interface of a socket left
	// joined after a change (each is logged through Logf too). One that
	// lasts is passed here each time it is met (every Poll for the last)
	// and logged once per text. A failure on one interface while another
	// works (a send, a join, a leave), a socket option and a re-read of
	// the interface table are logged only, once per interface and error
	// text (again after a success). The errors Browse and Announce end
	// with are returned, not passed here.
	Error func(err error)
	// Responder, when set, is told by each Announce when it stops and
	// starts answering, in pairs: ErrPortHeld once when port 5353 is found
	// held by another responder (the driver then only browses), then nil
	// when that Announce gets the port or returns. An Announce that
	// answers from the start makes no call.
	Responder func(off error)
}

// Driver is one SDK instance's responder and browser. Announce and Browse
// each own a socket and may run (and restart) independently.
type Driver struct {
	cfg Config

	mu           sync.Mutex
	ownInstances map[string]int       // lowercased instance FQDN → live Announce calls
	ownPeers     map[string]int       // lowercased peer id → live Announce calls
	ownQueries   map[uint16]time.Time // ids of our recent queries
}

// New returns a driver; zero Timing fields take the defaults. A negative
// interval, or QueryMin above QueryMax (both set), is refused. The fields
// the caller set are checked before the defaults fill the others, and a
// default yields to them: a QueryMin above the default QueryMax raises the
// cap to it, a QueryMax below the default QueryMin lowers the floor.
func New(cfg Config) (*Driver, error) {
	t := &cfg.Timing
	if err := t.check(); err != nil {
		return nil, err
	}
	def := DefaultTiming()
	switch {
	case t.QueryMin == 0 && t.QueryMax == 0:
		t.QueryMin, t.QueryMax = def.QueryMin, def.QueryMax
	case t.QueryMax == 0:
		t.QueryMax = max(def.QueryMax, t.QueryMin)
	case t.QueryMin == 0:
		t.QueryMin = min(def.QueryMin, t.QueryMax)
	}
	if t.AnnounceGaps == nil {
		t.AnnounceGaps = def.AnnounceGaps
	}
	if t.Poll == 0 {
		t.Poll = def.Poll
	}
	if t.TTL == 0 {
		t.TTL = def.TTL
	}
	if t.TTLUnit == 0 {
		t.TTLUnit = def.TTLUnit
	}
	if t.Tick == 0 {
		t.Tick = def.Tick
	}
	if t.Resolve == 0 {
		t.Resolve = def.Resolve
	}
	if cfg.Stats == nil {
		cfg.Stats = &Stats{}
	}
	return &Driver{cfg: cfg, ownInstances: map[string]int{}, ownPeers: map[string]int{}, ownQueries: map[uint16]time.Time{}}, nil
}

// check refuses a timing the loops cannot run on, from the fields the
// caller set (zero ones are not checked: they take a default): a negative
// interval (a ticker panics on one, a negative TTL unit or gap makes
// records expire before they are held), or a query backoff whose floor is
// above its cap.
func (t Timing) check() error {
	for _, v := range []struct {
		name string
		d    time.Duration
	}{
		{"QueryMin", t.QueryMin}, {"QueryMax", t.QueryMax}, {"Poll", t.Poll},
		{"TTLUnit", t.TTLUnit}, {"Tick", t.Tick}, {"Resolve", t.Resolve},
	} {
		if v.d < 0 {
			return fmt.Errorf("mdns: Timing.%s is negative (%v)", v.name, v.d)
		}
	}
	for i, g := range t.AnnounceGaps {
		if g < 0 {
			return fmt.Errorf("mdns: Timing.AnnounceGaps[%d] is negative (%v)", i, g)
		}
	}
	if t.QueryMin != 0 && t.QueryMax != 0 && t.QueryMin > t.QueryMax {
		return fmt.Errorf("mdns: Timing.QueryMin %v is above QueryMax %v", t.QueryMin, t.QueryMax)
	}
	return nil
}

func (d *Driver) logf(format string, args ...any) {
	if d.cfg.Logf != nil {
		d.cfg.Logf(format, args...)
	}
}

// fail logs err and hands it to Config.Error.
func (d *Driver) fail(err error) {
	d.logf("mdns: %v", err)
	if d.cfg.Error != nil {
		d.cfg.Error(err)
	}
}

func (d *Driver) addOwnInstance(s service) {
	d.mu.Lock()
	d.ownInstances[strings.ToLower(s.instance)]++
	d.ownPeers[strings.ToLower(s.peerId)]++
	d.mu.Unlock()
}

func (d *Driver) removeOwnInstance(s service) {
	d.mu.Lock()
	dec := func(m map[string]int, k string) {
		if m[k]--; m[k] <= 0 {
			delete(m, k)
		}
	}
	dec(d.ownInstances, strings.ToLower(s.instance))
	dec(d.ownPeers, strings.ToLower(s.peerId))
	d.mu.Unlock()
}

// isOwnPeer says whether an instance's first label is one of the peer ids
// this driver announces (under any service type).
func (d *Driver) isOwnPeer(label string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.ownPeers[strings.ToLower(label)] > 0
}

func (d *Driver) isOwnInstance(name string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.ownInstances[strings.ToLower(name)] > 0
}

// newQueryID returns a random non-zero id and remembers it for a minute,
// so this driver's responder can tell its own browser's queries.
func (d *Driver) newQueryID() uint16 {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := time.Now()
	for id, at := range d.ownQueries {
		if now.Sub(at) > time.Minute {
			delete(d.ownQueries, id)
		}
	}
	for {
		id := uint16(rand.IntN(0xffff) + 1)
		if _, used := d.ownQueries[id]; !used {
			d.ownQueries[id] = now
			return id
		}
	}
}

func (d *Driver) isOwnQuery(id uint16) bool {
	if id == 0 {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	_, ok := d.ownQueries[id]
	return ok
}

// packet is one datagram read by a reader goroutine.
type packet struct {
	b       []byte
	ifIndex int
	src     *net.UDPAddr
}

// reader reads c until it is closed; stop closes it and waits.
type reader struct {
	c    PacketConn
	done chan struct{}
	err  chan error
	wg   sync.WaitGroup
}

func startReader(c PacketConn, out chan<- packet) *reader {
	r := &reader{c: c, done: make(chan struct{}), err: make(chan error, 1)}
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		buf := make([]byte, 9000)
		for {
			n, idx, src, err := c.ReadFrom(buf)
			if err != nil {
				select {
				case <-r.done:
				default:
					r.err <- err
				}
				return
			}
			p := packet{b: append([]byte(nil), buf[:n]...), ifIndex: idx, src: src}
			select {
			case out <- p:
			case <-r.done:
				return
			}
		}
	}()
	return r
}

func (r *reader) stop() {
	close(r.done)
	_ = r.c.Close()
	r.wg.Wait()
}

// ifaceSet tracks the joined interfaces of one socket.
type ifaceSet struct {
	byIndex map[int]Iface
	own     map[string]bool // every IPv4 of the last table
	// warned is the error last logged for an interface index (a send, a
	// join or a leave that failed), until a send or a join there works;
	// a joined interface listed here is failing its sends.
	warned map[int]string
	// tableErr is the table read error last logged.
	tableErr string
	// stopped is the failure last logged for leaving no interface joined,
	// until a poll without it.
	stopped string
	// opened is the socket option warning last logged by an open into
	// this set (a set kept across tries of port 5353 logs it once).
	opened string
}

func newIfaceSet() *ifaceSet {
	return &ifaceSet{byIndex: map[int]Iface{}, warned: map[int]string{}}
}

// warn logs a failure on one interface once per error text.
func (s *ifaceSet) warn(d *Driver, idx int, err error) {
	if s.warned[idx] != err.Error() {
		s.warned[idx] = err.Error()
		d.logf("mdns: %v", err)
	}
}

// allFailing says whether every joined interface's last send failed.
func (s *ifaceSet) allFailing() bool {
	for idx := range s.byIndex {
		if _, bad := s.warned[idx]; !bad {
			return false
		}
	}
	return len(s.byIndex) > 0
}

// ifaceChange is a row whose addresses or prefixes changed: the row it
// was and the row it is.
type ifaceChange struct{ old, new Iface }

// ifaceDiff is what a new table changed in a set: rows gone, rows changed
// and rows new.
type ifaceDiff struct {
	removed []Iface
	changed []ifaceChange
	added   []Iface
}

func (df ifaceDiff) any() bool {
	return len(df.removed)+len(df.changed)+len(df.added) > 0
}

// update applies a new table: joins new interfaces and leaves gone ones.
// A row kept under its index with other addresses or prefixes is changed,
// neither gone nor new: its records are still valid except the A records
// of the addresses it lost.
func (s *ifaceSet) update(c PacketConn, table []Iface, d *Driver) (df ifaceDiff, joinErr error) {
	s.own = ownIPs(table)
	next := map[int]Iface{}
	for _, f := range Usable(table) {
		next[f.Index] = f
	}
	for idx, old := range s.byIndex {
		nf, ok := next[idx]
		if !ok {
			df.removed = append(df.removed, old)
			if err := c.LeaveGroup(old); err != nil {
				s.warn(d, idx, fmt.Errorf("leave %s (#%d): %w", old.Name, old.Index, err))
			} else {
				delete(s.warned, idx)
			}
			delete(s.byIndex, idx)
			continue
		}
		if nf.key() != old.key() {
			df.changed = append(df.changed, ifaceChange{old, nf})
			s.byIndex[idx] = nf
		}
	}
	for idx, nf := range next {
		if _, ok := s.byIndex[idx]; ok {
			continue
		}
		if err := c.JoinGroup(nf); err != nil {
			if errors.Is(err, syscall.EADDRINUSE) {
				// The socket is still a member: a LeaveGroup that failed
				// earlier, or an index that came back. Joined, then.
				d.logf("mdns: join %s (#%d): already a member", nf.Name, nf.Index)
			} else {
				// Logged; it stops discovery only when no interface is
				// left joined, which the caller decides.
				err = fmt.Errorf("join %s (#%d): %w", nf.Name, nf.Index, err)
				s.warn(d, idx, err)
				if joinErr == nil {
					joinErr = err
				}
				continue
			}
		}
		delete(s.warned, idx)
		s.byIndex[idx] = nf
		df.added = append(df.added, nf)
	}
	return df, joinErr
}

// lostIPs are the addresses of a changed row that its new row no longer
// has.
func (ch ifaceChange) lostIPs() []net.IP {
	var out []net.IP
	for _, ip := range ch.old.IPv4 {
		if !slices.ContainsFunc(ch.new.IPv4, ip.Equal) {
			out = append(out, ip)
		}
	}
	return out
}

func (s *ifaceSet) list() []Iface {
	out := make([]Iface, 0, len(s.byIndex))
	for _, f := range s.byIndex {
		out = append(out, f)
	}
	return out
}

func (s *ifaceSet) isOwn(src *net.UDPAddr) bool {
	return src != nil && s.own[src.IP.String()]
}

// open opens a group socket and joins every usable interface. It fails when
// no interface could be joined. set is the set to join into, nil for a
// new one: one kept across failed tries (the browser trying port 5353
// again every Poll) logs each join failure and option warning once.
func (d *Driver) open(set *ifaceSet) (PacketConn, *ifaceSet, error) {
	table, err := d.cfg.Table()
	if err != nil {
		return nil, nil, fmt.Errorf("interface table: %w", err)
	}
	if len(Usable(table)) == 0 {
		return nil, nil, ErrNoInterfaces
	}
	c, err := d.cfg.Open()
	if err != nil {
		return nil, nil, err
	}
	if set == nil {
		set = newIfaceSet()
	}
	if w, ok := c.(interface{ OpenWarning() error }); ok && w.OpenWarning() != nil && w.OpenWarning().Error() != set.opened {
		set.opened = w.OpenWarning().Error()
		d.logf("mdns: %v", w.OpenWarning()) // an option: discovery runs without it
	}
	_, jerr := set.update(c, table, d)
	if len(set.byIndex) == 0 {
		c.Close()
		return nil, nil, jerr
	}
	return c, set, nil
}

// openLegacy opens the ephemeral socket of browse-only mode: it joins no
// group (multicast to 5353 never reaches its port), and its set lists the
// usable interfaces its queries go out of.
func (d *Driver) openLegacy() (PacketConn, *ifaceSet, error) {
	table, err := d.cfg.Table()
	if err != nil {
		return nil, nil, fmt.Errorf("interface table: %w", err)
	}
	if len(Usable(table)) == 0 {
		return nil, nil, ErrNoInterfaces
	}
	c, err := d.cfg.OpenEphemeral()
	if err != nil {
		return nil, nil, err
	}
	if w, ok := c.(interface{ OpenWarning() error }); ok && w.OpenWarning() != nil {
		d.logf("mdns: %v", w.OpenWarning())
	}
	set := newIfaceSet()
	_, _ = set.update(noGroup{c}, table, d)
	return c, set, nil
}

// noGroup is a socket that joins nothing: the ephemeral socket's set
// tracks the interfaces without memberships.
type noGroup struct{ PacketConn }

func (noGroup) JoinGroup(Iface) error  { return nil }
func (noGroup) LeaveGroup(Iface) error { return nil }

// ErrNoInterfaces means the table has no usable interface.
var ErrNoInterfaces = errors.New("no usable multicast interface with IPv4")

// poll re-reads the table into set and returns what changed. A table that
// cannot be read keeps the interfaces as they were (logged once per
// text); a change that leaves no interface joined after a join failed
// stops discovery: reported through Config.Error on every poll it lasts
// (so the failure is not lost when the error is cleared meanwhile),
// logged once per text until a poll without it (an interface joined, or
// none usable and so no join failed).
func (d *Driver) poll(c PacketConn, set *ifaceSet) ifaceDiff {
	table, err := d.cfg.Table()
	if err != nil {
		if err.Error() != set.tableErr {
			set.tableErr = err.Error()
			d.logf("mdns: interface table: %v", err)
		}
		return ifaceDiff{}
	}
	set.tableErr = ""
	df, jerr := set.update(c, table, d)
	if len(set.byIndex) > 0 || jerr == nil {
		set.stopped = ""
	} else {
		if jerr.Error() != set.stopped {
			set.stopped = jerr.Error()
			d.logf("mdns: no interface joined: %v", jerr)
		}
		if d.cfg.Error != nil {
			d.cfg.Error(jerr)
		}
	}
	return df
}

// send writes b out of each interface. A failure is logged once per
// interface and error text; it is reported through Config.Error only when
// every interface of the socket is failing its sends (discovery stopped).
func (d *Driver) send(c PacketConn, set *ifaceSet, b []byte, ifaces []Iface, dst *net.UDPAddr) error {
	var first error
	for _, f := range ifaces {
		err := c.WriteTo(b, f, dst)
		if err == nil {
			delete(set.warned, f.Index)
			continue
		}
		err = fmt.Errorf("send on %s (#%d): %w", f.Name, f.Index, err)
		set.warn(d, f.Index, err)
		if set.allFailing() && d.cfg.Error != nil {
			d.cfg.Error(err)
		}
		if first == nil {
			first = err
		}
	}
	return first
}
