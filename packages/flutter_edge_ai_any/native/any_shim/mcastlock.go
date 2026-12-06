package main

import (
	"errors"
	"sync"
)

// The Wi-Fi multicast lock (design r2 §3, O1). Without one Android keeps
// its multicast filter on, and wherever the firmware runs APF it drops
// IPv4 mDNS (ApfFilter DROPPED_MDNS / DROPPED_IPV4_MULTICAST). The driver
// takes the lock for each browse session and gives it back when the
// session ends; info().p2p.multicastLock says where it stands:
//
//	held | released | unavailable: <reason> | failed: <reason>
//
// The JNI part is mcastlock_android.go; elsewhere the layer says
// "unavailable: not Android".

// lockLayer is the platform side, injected in tests.
type lockLayer interface {
	acquire() error
	release() error
}

// errLockUnavailable marks an acquire that could not even be tried (no
// JavaVM below API 31, not Android); anything else is a failure.
type errLockUnavailable struct{ reason string }

func (e errLockUnavailable) Error() string { return e.reason }

const (
	lockHeld     = "held"
	lockReleased = "released"
)

// multicastLock counts the browse sessions of the process (one per open
// account with discovery on) and holds the lock while there is one.
type multicastLock struct {
	mu       sync.Mutex
	layer    lockLayer
	logf     func(string, ...any)
	sessions int
	held     bool
	status   string
}

func newMulticastLock(layer lockLayer, logf func(string, ...any)) *multicastLock {
	return &multicastLock{layer: layer, logf: logf, status: lockReleased}
}

// begin is called when a browse session starts: it acquires unless the
// lock is held, so a failed acquire is retried by the next session.
func (l *multicastLock) begin() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sessions++
	if l.held {
		return
	}
	err := l.layer.acquire()
	var un errLockUnavailable
	switch {
	case err == nil:
		l.held, l.status = true, lockHeld
		return
	case errors.As(err, &un):
		l.status = "unavailable: " + un.reason
	default:
		l.status = "failed: " + err.Error()
	}
	l.logf("multicast lock %s", l.status)
}

// end is called when a browse session ends: the last one releases.
func (l *multicastLock) end() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.sessions > 0 {
		l.sessions--
	}
	if l.sessions > 0 || !l.held {
		return
	}
	if err := l.layer.release(); err != nil {
		// Still counted as held: the next end-of-session tries again.
		l.status = "failed: release: " + err.Error()
		l.logf("multicast lock %s", l.status)
		return
	}
	l.held, l.status = false, lockReleased
}

// state is info().p2p.multicastLock.
func (l *multicastLock) state() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.status
}
