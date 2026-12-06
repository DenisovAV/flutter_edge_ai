//go:build unix

package mdns

import (
	"context"
	"fmt"
	"net"
	"sync"
	"syscall"

	"golang.org/x/net/ipv4"
)

// udpConn is the real socket. Every option takes the interface by index
// (Iface.Net), so nothing here enumerates interfaces.
type udpConn struct {
	c  net.PacketConn
	p  *ipv4.PacketConn
	mu sync.Mutex // SetMulticastInterface + WriteTo are one step
	// warn is an option that failed without making the socket unusable.
	warn error
}

// OpenWarning is the option that failed at open without failing it (the
// multicast TTL: RFC 6762 §11 asks for 255, a socket left at 1 still
// reaches the link), or nil.
func (u *udpConn) OpenWarning() error { return u.warn }

// OpenGroup binds udp4 224.0.0.251:5353 with SO_REUSEADDR only, so it
// shares the port with the system's responder (Android's NsdService,
// mDNSResponder, Avahi). Never SO_REUSEPORT: on Linux that would let the
// kernel spread unicast datagrams over the sharing sockets. Multicast
// loopback stays on (another app on this device is a peer too); the
// browser and responder filter their own packets.
//
// The conflict with a responder that does not share the port works both
// ways. If Android 12-13's legacy mdnsd (uid mdnsr) binds 0.0.0.0:5353
// with SO_REUSEPORT only, it cannot bind while this socket holds the port
// either, so while an app of ours browses, the system's NSD (NsdManager)
// may find nothing for every app on such a phone. A hypothesis from the
// source, not verified on a device.
func OpenGroup() (PacketConn, error) {
	return listen("224.0.0.251:5353", true)
}

// OpenEphemeral binds udp4 0.0.0.0:0: the socket of browse-only mode,
// whose legacy queries are answered by unicast to it.
func OpenEphemeral() (PacketConn, error) {
	return listen("0.0.0.0:0", false)
}

func listen(addr string, reuse bool) (PacketConn, error) {
	lc := net.ListenConfig{}
	if reuse {
		lc.Control = func(_, _ string, rc syscall.RawConn) error {
			var serr error
			if err := rc.Control(func(fd uintptr) {
				serr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
			}); err != nil {
				return err
			}
			return serr
		}
	}
	c, err := lc.ListenPacket(context.Background(), "udp4", addr)
	if err != nil {
		return nil, err
	}
	p := ipv4.NewPacketConn(c)
	if err := p.SetControlMessage(ipv4.FlagInterface, true); err != nil {
		c.Close()
		return nil, err
	}
	if err := p.SetMulticastLoopback(true); err != nil {
		c.Close()
		return nil, err
	}
	u := &udpConn{c: c, p: p}
	if err := p.SetMulticastTTL(255); err != nil {
		u.warn = fmt.Errorf("multicast TTL 255 on %s: %w", addr, err)
	}
	return u, nil
}

func (u *udpConn) ReadFrom(b []byte) (int, int, *net.UDPAddr, error) {
	n, cm, src, err := u.p.ReadFrom(b)
	if err != nil {
		return 0, 0, nil, err
	}
	idx := 0
	if cm != nil {
		idx = cm.IfIndex
	}
	ua, _ := src.(*net.UDPAddr)
	return n, idx, ua, nil
}

func (u *udpConn) WriteTo(b []byte, ifi Iface, dst *net.UDPAddr) error {
	u.mu.Lock()
	defer u.mu.Unlock()
	if err := u.p.SetMulticastInterface(ifi.Net()); err != nil {
		return err
	}
	_, err := u.p.WriteTo(b, nil, dst)
	return err
}

func (u *udpConn) JoinGroup(ifi Iface) error {
	return u.p.JoinGroup(ifi.Net(), &net.UDPAddr{IP: Group})
}

func (u *udpConn) LeaveGroup(ifi Iface) error {
	return u.p.LeaveGroup(ifi.Net(), &net.UDPAddr{IP: Group})
}

func (u *udpConn) Close() error { return u.c.Close() }
