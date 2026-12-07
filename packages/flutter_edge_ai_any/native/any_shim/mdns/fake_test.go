package mdns

import (
	"errors"
	"net"
	"sync"
	"time"

	"github.com/miekg/dns"
)

// fakeNet is a set of links (named broadcast domains) with hosts on them.
// Multicast sent on a link reaches every group socket joined to it,
// including the sender's own (multicast loopback); unicast reaches the
// socket bound to the destination's address and port.
type fakeNet struct {
	mu    sync.Mutex
	hosts []*fakeHost
	conns []*fakeConn
	log   []sent
	// edit, when set, may rewrite or drop (nil) a packet before delivery.
	edit func(from *fakeHost, dst *net.UDPAddr, b []byte) []byte
}

type sent struct {
	at   time.Time
	from string
	src  *net.UDPAddr
	dst  *net.UDPAddr
	link string
	msg  *dns.Msg
}

type fakeIface struct {
	Iface
	link string
}

type fakeHost struct {
	net      *fakeNet
	name     string
	ifaces   []fakeIface
	nextPort int
	tableErr error
	// groupErr, when set, refuses the group socket (5353 held elsewhere).
	groupErr error
}

func newFakeNet() *fakeNet { return &fakeNet{} }

func (n *fakeNet) host(name string, ifaces ...fakeIface) *fakeHost {
	n.mu.Lock()
	defer n.mu.Unlock()
	h := &fakeHost{net: n, name: name, ifaces: ifaces, nextPort: 40000}
	n.hosts = append(n.hosts, h)
	return h
}

// wifi is a usable interface on link "lan".
func wifi(index int, ip string) fakeIface {
	return fakeIface{iface(index, "wlan0", ip), "lan"}
}

// iface is a usable interface with one address in a /24, built through
// MergeTable as the real table is.
func iface(index int, name, ip string) Iface {
	return MergeTable([]Row{{Name: name, Index: index, Up: true, Multicast: true, IPv4: net.ParseIP(ip), Mask: net.CIDRMask(24, 32)}})[0]
}

func (h *fakeHost) table() ([]Iface, error) {
	h.net.mu.Lock()
	defer h.net.mu.Unlock()
	if h.tableErr != nil {
		return nil, h.tableErr
	}
	out := make([]Iface, len(h.ifaces))
	for i, f := range h.ifaces {
		out[i] = f.Iface
	}
	return out, nil
}

func (h *fakeHost) setIfaces(ifaces ...fakeIface) {
	h.net.mu.Lock()
	h.ifaces = ifaces
	h.net.mu.Unlock()
}

func (h *fakeHost) iface(index int) (fakeIface, bool) {
	for _, f := range h.ifaces {
		if f.Index == index {
			return f, true
		}
	}
	return fakeIface{}, false
}

func (h *fakeHost) open(port int) *fakeConn {
	h.net.mu.Lock()
	defer h.net.mu.Unlock()
	if port == 0 {
		h.nextPort++
		port = h.nextPort
	}
	c := &fakeConn{host: h, port: port, joined: map[int]bool{}, in: make(chan fakePkt, 256), closed: make(chan struct{})}
	h.net.conns = append(h.net.conns, c)
	return c
}

func (h *fakeHost) group() Opener {
	return func() (PacketConn, error) {
		h.net.mu.Lock()
		err := h.groupErr
		h.net.mu.Unlock()
		if err != nil {
			return nil, err
		}
		return h.open(Port), nil
	}
}

func (h *fakeHost) setGroupErr(err error) {
	h.net.mu.Lock()
	h.groupErr = err
	h.net.mu.Unlock()
}
func (h *fakeHost) ephemeral() Opener {
	return func() (PacketConn, error) { return h.open(0), nil }
}

type fakePkt struct {
	b       []byte
	ifIndex int
	src     *net.UDPAddr
}

type fakeConn struct {
	host      *fakeHost
	port      int
	joined    map[int]bool
	in        chan fakePkt
	closed    chan struct{}
	closeOnce sync.Once
}

var errClosed = errors.New("closed")

func (c *fakeConn) ReadFrom(b []byte) (int, int, *net.UDPAddr, error) {
	select {
	case p := <-c.in:
		return copy(b, p.b), p.ifIndex, p.src, nil
	case <-c.closed:
		return 0, 0, nil, errClosed
	}
}

func (c *fakeConn) WriteTo(b []byte, ifi Iface, dst *net.UDPAddr) error {
	n := c.host.net
	n.mu.Lock()
	defer n.mu.Unlock()
	f, ok := c.host.iface(ifi.Index)
	if !ok || len(f.IPv4) == 0 {
		return errors.New("no such interface")
	}
	src := &net.UDPAddr{IP: f.IPv4[0], Port: c.port}
	m := &dns.Msg{}
	_ = m.Unpack(b)
	n.log = append(n.log, sent{at: time.Now(), from: c.host.name, src: src, dst: dst, link: f.link, msg: m})
	if n.edit != nil {
		if b = n.edit(c.host, dst, b); b == nil {
			return nil
		}
	}
	for _, to := range n.conns {
		select {
		case <-to.closed:
			continue
		default:
		}
		for _, tf := range to.host.ifaces {
			deliver := false
			if dst.IP.Equal(Group) {
				deliver = to.port == Port && to.joined[tf.Index] && tf.link == f.link
			} else {
				deliver = to.port == dst.Port && tf.link == f.link && containsIP(tf.IPv4, dst.IP)
			}
			if deliver {
				select {
				case to.in <- fakePkt{b: append([]byte(nil), b...), ifIndex: tf.Index, src: src}:
				default:
				}
				break
			}
		}
	}
	return nil
}

func containsIP(ips []net.IP, ip net.IP) bool {
	for _, x := range ips {
		if x.Equal(ip) {
			return true
		}
	}
	return false
}

func (c *fakeConn) JoinGroup(ifi Iface) error {
	c.host.net.mu.Lock()
	defer c.host.net.mu.Unlock()
	c.joined[ifi.Index] = true
	return nil
}

func (c *fakeConn) LeaveGroup(ifi Iface) error {
	c.host.net.mu.Lock()
	defer c.host.net.mu.Unlock()
	delete(c.joined, ifi.Index)
	return nil
}

func (c *fakeConn) Close() error {
	c.closeOnce.Do(func() { close(c.closed) })
	return nil
}

// sentBy returns the logged packets of one host matching keep.
func (n *fakeNet) sentBy(host string, keep func(sent) bool) []sent {
	n.mu.Lock()
	defer n.mu.Unlock()
	var out []sent
	for _, s := range n.log {
		if s.from == host && keep(s) {
			out = append(out, s)
		}
	}
	return out
}

// fastTiming runs the protocol in milliseconds.
func fastTiming() Timing {
	return Timing{
		AnnounceGaps: []time.Duration{40 * time.Millisecond, 80 * time.Millisecond},
		QueryMin:     20 * time.Millisecond,
		QueryMax:     160 * time.Millisecond,
		Poll:         30 * time.Millisecond,
		TTL:          120,
		TTLUnit:      10 * time.Millisecond,
		Tick:         5 * time.Millisecond,
		Resolve:      20 * time.Millisecond,
	}
}

// scaledTiming is DefaultTiming with a second shrunk to unit: the same
// ratios between query backoff, polls and TTLs as on a device.
func scaledTiming(unit time.Duration) Timing {
	t := DefaultTiming()
	scale := func(d time.Duration) time.Duration { return d * unit / time.Second }
	for i, g := range t.AnnounceGaps {
		t.AnnounceGaps[i] = scale(g)
	}
	t.QueryMin, t.QueryMax, t.Poll = scale(t.QueryMin), scale(t.QueryMax), scale(t.Poll)
	t.Tick, t.Resolve = scale(t.Tick), scale(t.Resolve)
	t.TTLUnit = unit
	return t
}

func (h *fakeHost) driver(stats *Stats) *Driver {
	return newDriver(Config{Table: h.table, Open: h.group(), OpenEphemeral: h.ephemeral(), Timing: fastTiming(), Stats: stats})
}

// newDriver is New for a configuration a test knows is valid.
func newDriver(cfg Config) *Driver {
	d, err := New(cfg)
	if err != nil {
		panic(err)
	}
	return d
}
