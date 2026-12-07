package mdns

import (
	"errors"
	"fmt"
	"strings"
	"syscall"

	"github.com/miekg/dns"
)

// Verdict is what the possibility probe found.
type Verdict int

const (
	// Possible: a usable interface, and a socket binds, joins and sends on
	// it (on the ephemeral socket of browse-only mode while 5353 is held).
	Possible Verdict = iota
	// NoInterfaces: no usable interface in the table (the error is
	// ErrNoInterfaces).
	NoInterfaces
	// Restricted: the OS refused the table or the socket (EACCES/EPERM),
	// as Android 17's local network protection does for an app without
	// ACCESS_LOCAL_NETWORK.
	Restricted
	// Unknown: something else failed (the table, the socket, or every
	// interface's join or send); the error says what.
	Unknown
)

func (v Verdict) String() string {
	switch v {
	case NoInterfaces:
		return "nointerfaces"
	case Restricted:
		return "restricted"
	case Unknown:
		return "unknown"
	default:
		return "possible"
	}
}

// probeName is asked once by the probe: a name nobody holds, so the send
// costs one small packet and no answers.
const probeName = "any-shim-probe.local."

// Probe decides whether discovery can run: the table must have a usable
// interface, and a group socket must bind, join and send one query on at
// least one of them. No usable interface is NoInterfaces with
// ErrNoInterfaces. While port 5353 is held by another responder
// (EADDRINUSE) the ephemeral socket of browse-only mode (openEph) must
// bind and send instead. EACCES or EPERM at any step is Restricted; any
// other failure is Unknown, unless an interface passed: then Possible,
// with the failures of the others as the error.
func Probe(table func() ([]Iface, error), open, openEph Opener) (Verdict, error) {
	t, err := table()
	if err != nil {
		return verdictOf(err), err
	}
	usable := Usable(t)
	if len(usable) == 0 {
		return NoInterfaces, ErrNoInterfaces
	}
	c, err := open()
	group := true
	if errors.Is(err, syscall.EADDRINUSE) && openEph != nil {
		c, err = openEph()
		group = false
	}
	if err != nil {
		return verdictOf(err), err
	}
	defer c.Close()
	q, err := query(0, probeName, dns.TypeA)
	if err != nil {
		return Unknown, err
	}
	var failed []error
	passed := 0
	for _, f := range usable {
		if group {
			if err := c.JoinGroup(f); err != nil && !errors.Is(err, syscall.EADDRINUSE) {
				if denied(err) {
					return Restricted, err
				}
				failed = append(failed, fmt.Errorf("join %s (#%d): %w", f.Name, f.Index, err))
				continue
			}
		}
		if err := c.WriteTo(q, f, GroupAddr()); err != nil {
			if denied(err) {
				return Restricted, err
			}
			failed = append(failed, fmt.Errorf("send on %s (#%d): %w", f.Name, f.Index, err))
			continue
		}
		passed++
	}
	if passed == 0 {
		return Unknown, lineErrorsOf(failed)
	}
	return Possible, lineErrorsOf(failed)
}

// lineErrors are a probe's per-interface failures: one line joined with
// "; " (errors.Join's newlines would split driverError and a logcat
// line), and errors.Is and errors.As still reach each cause. A pointer, as
// errors.Join's is, so == on two of them does not panic.
type lineErrors struct{ errs []error }

// lineErrorsOf is nil for no failure, else the failures as one error.
func lineErrorsOf(errs []error) error {
	if len(errs) == 0 {
		return nil
	}
	return &lineErrors{errs: errs}
}

func (l *lineErrors) Error() string {
	s := make([]string, len(l.errs))
	for i, e := range l.errs {
		s[i] = e.Error()
	}
	return strings.Join(s, "; ")
}

func (l *lineErrors) Unwrap() []error { return append([]error(nil), l.errs...) }

// verdictOf is Restricted for a refusal, Unknown for anything else.
func verdictOf(err error) Verdict {
	if denied(err) {
		return Restricted
	}
	return Unknown
}

// denied is the OS refusing the operation, not the network failing it.
func denied(err error) bool {
	return errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM)
}
