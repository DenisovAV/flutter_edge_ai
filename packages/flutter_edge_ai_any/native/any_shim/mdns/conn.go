package mdns

import (
	"net"
)

// Port and Group are the mDNS port and IPv4 group (RFC 6762).
const Port = 5353

// Group is 224.0.0.251.
var Group = net.IPv4(224, 0, 0, 251).To4()

// GroupAddr is the mDNS destination.
func GroupAddr() *net.UDPAddr { return &net.UDPAddr{IP: Group, Port: Port} }

// PacketConn is the socket the responder and the browser run over: the
// real one (OpenGroup, OpenEphemeral) or a test's fake network.
type PacketConn interface {
	// ReadFrom reads one datagram, with the index of the interface it
	// arrived on (0 when the platform did not say).
	ReadFrom(b []byte) (n int, ifIndex int, src *net.UDPAddr, err error)
	// WriteTo sends b to dst out of the given interface.
	WriteTo(b []byte, ifi Iface, dst *net.UDPAddr) error
	// JoinGroup and LeaveGroup join 224.0.0.251 on one interface.
	JoinGroup(ifi Iface) error
	LeaveGroup(ifi Iface) error
	Close() error
}

// Opener opens a socket: the group socket (bound to 224.0.0.251:5353) or
// an ephemeral one (0.0.0.0:0) for QU queries.
type Opener func() (PacketConn, error)
