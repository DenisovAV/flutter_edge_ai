// Package mdns is the shim's own mDNS/DNS-SD responder and browser, used
// where the SDK's built-in one (brutella/dnssd) cannot run: on Android an
// app may not bind a NETLINK_ROUTE socket (Android 11+), so net.Interfaces,
// net.InterfaceAddrs and (*net.Interface).Addrs all fail there. This
// package never calls them: the caller hands it an interface table (on
// Android read with getifaddrs + if_nametoindex) and every socket option
// takes a *net.Interface built from that table.
//
// The package is pure Go and runs over an injectable PacketConn, so the
// protocol is tested on any host over a fake network.
package mdns

import (
	"net"
	"slices"
	"strconv"
	"strings"
)

// Row is one entry of the platform's address list (getifaddrs): one per
// interface and address family. IPv4 is nil for a non-IPv4 entry.
type Row struct {
	Name         string
	Index        int // if_nametoindex; 0 when it failed
	Up           bool
	Multicast    bool
	Loopback     bool
	PointToPoint bool
	IPv4         net.IP
	// Mask is the IPv4 entry's netmask (nil: a host route, /32).
	Mask net.IPMask
}

// Iface is one interface of the merged table.
type Iface struct {
	Index        int
	Name         string
	Up           bool
	Multicast    bool
	Loopback     bool
	PointToPoint bool
	IPv4         []net.IP
	// Subnets are the IPv4 networks of the interface: Subnets[i] is the
	// network of IPv4[i] (MergeTable keeps the two in step).
	Subnets []*net.IPNet
}

// MergeTable merges getifaddrs rows into one row per interface name, in
// the order of first appearance, keeping each distinct IPv4 once.
func MergeTable(rows []Row) []Iface {
	var out []Iface
	pos := map[string]int{}
	for _, r := range rows {
		i, ok := pos[r.Name]
		if !ok {
			i = len(out)
			pos[r.Name] = i
			out = append(out, Iface{Name: r.Name})
		}
		f := &out[i]
		if f.Index == 0 {
			f.Index = r.Index
		}
		f.Up = f.Up || r.Up
		f.Multicast = f.Multicast || r.Multicast
		f.Loopback = f.Loopback || r.Loopback
		f.PointToPoint = f.PointToPoint || r.PointToPoint
		if ip4 := r.IPv4.To4(); ip4 != nil && !slices.ContainsFunc(f.IPv4, ip4.Equal) {
			f.IPv4 = append(f.IPv4, ip4)
			mask := r.Mask
			if len(mask) != net.IPv4len {
				mask = net.CIDRMask(32, 32)
			}
			f.Subnets = append(f.Subnets, &net.IPNet{IP: ip4.Mask(mask), Mask: mask})
		}
	}
	return out
}

// Usable says whether mDNS runs on the interface: up, multicast, not
// loopback or point-to-point, with an index and an IPv4 address.
func (f Iface) Usable() bool {
	return f.Up && f.Multicast && !f.Loopback && !f.PointToPoint && f.Index > 0 && len(f.IPv4) > 0
}

// Net is the *net.Interface the socket options take. Built from the table,
// never looked up (a lookup reaches netlink).
func (f Iface) Net() *net.Interface {
	return &net.Interface{Index: f.Index, Name: f.Name, Flags: net.FlagUp | net.FlagMulticast}
}

// Usable returns the usable interfaces of a table.
func Usable(table []Iface) []Iface {
	var out []Iface
	for _, f := range table {
		if f.Usable() {
			out = append(out, f)
		}
	}
	return out
}

// key identifies an interface, its addresses and their prefixes; a change
// of any is an interface change (a new prefix changes which legacy askers
// are on-link). Subnets[i] is the network of IPv4[i].
func (f Iface) key() string {
	ips := make([]string, len(f.IPv4))
	for i, ip := range f.IPv4 {
		ips[i] = ip.String()
		if i < len(f.Subnets) {
			ones, _ := f.Subnets[i].Mask.Size()
			ips[i] += "/" + strconv.Itoa(ones)
		}
	}
	slices.Sort(ips)
	return f.Name + "#" + strconv.Itoa(f.Index) + "=" + strings.Join(ips, ",")
}

// Fingerprint summarizes the usable interfaces; equal tables give equal
// fingerprints whatever their order.
func Fingerprint(table []Iface) string {
	var parts []string
	for _, f := range Usable(table) {
		parts = append(parts, f.key())
	}
	slices.Sort(parts)
	return strings.Join(parts, ";")
}

// OnLink says whether ip is inside one of the interface's IPv4 subnets.
func (f Iface) OnLink(ip net.IP) bool {
	for _, n := range f.Subnets {
		if n.Contains(ip) {
			return true
		}
	}
	return false
}

// ownIPs is the set of every IPv4 address of the table, usable or not.
func ownIPs(table []Iface) map[string]bool {
	m := map[string]bool{}
	for _, f := range table {
		for _, ip := range f.IPv4 {
			m[ip.String()] = true
		}
	}
	return m
}
