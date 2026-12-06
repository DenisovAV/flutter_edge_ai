package main

import (
	"errors"
	"sync"
	"time"
)

// The Wi-Fi multicast lock (design r2 §3, O1). Without one Android keeps
// its multicast filter on, and wherever the firmware runs APF it drops
// IPv4 mDNS (ApfFilter DROPPED_MDNS / DROPPED_IPV4_MULTICAST). The driver
// takes the lock for each browse session and gives it back when the
// session ends; info().p2p.multicastLock says where it stands:
//
//	held | released | unavailable: <reason> | failed: <reason>
//
// "held" whenever the platform lock is held, after a release that failed
// too (the release is then retried until it goes through); "failed" is an
// acquire that failed, retried while a session runs. Both failures also
// go to driverError.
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

// lockRetryEvery is how often a failed acquire (while a session runs) or a
// failed release (once none does) is tried again: the driver's interface
// poll interval.
const lockRetryEvery = 5 * time.Second

// multicastLock counts the browse sessions of the process (one per open
// account with discovery on) and holds the lock while there is one.
//
// The platform calls (JNI, then a WifiManager binder call) run one at a
// time under opMu and never under mu, so state() (info()) reads the last
// outcome without waiting for a slow WifiManager.
type multicastLock struct {
	opMu sync.Mutex // serialises the layer's calls

	mu       sync.Mutex // guards everything below
	layer    lockLayer
	every    time.Duration // the retry interval
	logf     func(string, ...any)
	failed   func(error) // a failed acquire or release
	sessions int
	held     bool
	status   string
	lastFail bool // the last layer call failed (not "unavailable")
	retrying bool // a retry loop runs
}

func newMulticastLock(layer lockLayer, logf func(string, ...any), failed func(error)) *multicastLock {
	return &multicastLock{layer: layer, every: lockRetryEvery, logf: logf, failed: failed, status: lockReleased}
}

// begin is called when a browse session starts: the lock is acquired
// unless it is held.
func (l *multicastLock) begin() {
	l.mu.Lock()
	l.sessions++
	l.mu.Unlock()
	l.sync()
}

// end is called when a browse session ends: the last one releases.
func (l *multicastLock) end() {
	l.mu.Lock()
	if l.sessions > 0 {
		l.sessions--
	}
	l.mu.Unlock()
	l.sync()
}

// sync makes at most one layer call to bring the platform lock to what the
// sessions want (held while there is one). A failure starts the retry
// loop; "unavailable" is not retried (nothing changes until the next
// session).
func (l *multicastLock) sync() {
	l.opMu.Lock()
	defer l.opMu.Unlock()
	l.mu.Lock()
	want, held, layer := l.sessions > 0, l.held, l.layer
	if want == held {
		if l.lastFail {
			// What failed is no longer wanted: an acquire whose sessions
			// all ended.
			l.lastFail = false
			l.status = lockReleased
			if held {
				l.status = lockHeld
			}
		}
		l.mu.Unlock()
		return
	}
	l.mu.Unlock()
	var err error
	if want {
		err = layer.acquire()
	} else {
		err = layer.release()
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lastFail = false
	var un errLockUnavailable
	switch {
	case err == nil:
		l.held = want
		l.status = lockReleased
		if want {
			l.status = lockHeld
		}
		return
	case errors.As(err, &un):
		l.status = "unavailable: " + un.reason
		l.logf("multicast lock %s", l.status)
		return
	case want:
		l.status = "failed: " + err.Error()
		l.logf("multicast lock %s (retried every %v)", l.status, l.every)
		err = errors.New("multicast lock acquire: " + err.Error())
	default:
		// The platform lock is still held, and the status says so.
		l.status = lockHeld
		l.logf("multicast lock release failed, still held (retried every %v): %v", l.every, err)
		err = errors.New("multicast lock release: " + err.Error())
	}
	l.lastFail = true
	if l.failed != nil {
		l.failed(err)
	}
	if !l.retrying {
		l.retrying = true
		go l.retry()
	}
}

// retry calls sync every lockRetryEvery until a call no longer fails. The
// exit is decided under mu, where a failure decides whether to start a
// loop, so a failure is never left without one.
func (l *multicastLock) retry() {
	l.mu.Lock()
	every := l.every
	l.mu.Unlock()
	for {
		time.Sleep(every)
		l.sync()
		l.mu.Lock()
		if !l.lastFail {
			l.retrying = false
			l.mu.Unlock()
			return
		}
		l.mu.Unlock()
	}
}

// state is info().p2p.multicastLock.
func (l *multicastLock) state() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.status
}
