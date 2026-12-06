package mdns

import (
	"errors"
	"syscall"

	"github.com/miekg/dns"
)

// Verdict is what the possibility probe found.
type Verdict int

const (
	// Possible: a usable interface, and the socket binds, joins and sends.
	Possible Verdict = iota
	// NoInterfaces: no usable interface in the table.
	NoInterfaces
	// Restricted: the OS refused the socket (EACCES/EPERM), as Android 17's
	// local network protection does for an app without ACCESS_LOCAL_NETWORK.
	Restricted
)

func (v Verdict) String() string {
	switch v {
	case NoInterfaces:
		return "nointerfaces"
	case Restricted:
		return "restricted"
	default:
		return "possible"
	}
}

// probeName is asked once by the probe: a name nobody holds, so the send
// costs one small packet and no answers.
const probeName = "any-shim-probe.local."

// Probe decides whether discovery can run: the table must have a usable
// interface, and a group socket must bind, join it and send one query.
// EACCES or EPERM at any step is Restricted; any other error is reported
// with Possible (the session's own error says it then).
func Probe(table func() ([]Iface, error), open Opener) (Verdict, error) {
	t, err := table()
	if err != nil {
		return NoInterfaces, err
	}
	usable := Usable(t)
	if len(usable) == 0 {
		return NoInterfaces, nil
	}
	c, err := open()
	if err != nil {
		return verdictOf(err), err
	}
	defer c.Close()
	q, err := query(0, probeName, dns.TypeA, false)
	if err != nil {
		return Possible, err
	}
	var first error
	for _, f := range usable {
		if err := c.JoinGroup(f); err != nil {
			if denied(err) {
				return Restricted, err
			}
			first = errors.Join(first, err)
			continue
		}
		if err := c.WriteTo(q, f, GroupAddr()); err != nil {
			if denied(err) {
				return Restricted, err
			}
			first = errors.Join(first, err)
		}
	}
	return Possible, first
}

func verdictOf(err error) Verdict {
	if denied(err) {
		return Restricted
	}
	return Possible
}

// denied is the OS refusing the operation, not the network failing it.
func denied(err error) bool {
	return errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM)
}
