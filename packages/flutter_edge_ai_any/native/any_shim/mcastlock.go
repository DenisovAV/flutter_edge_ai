package main

import (
	"errors"
	"fmt"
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
// acquire that failed, retried while a session runs. Every failed call
// goes to driverError (so a failure still current comes back after the
// probe clears it), and to the log once per failure text, again after a
// call goes through, after the failing call stops being wanted, and when
// a first session starts. A call that goes through afterwards clears
// driverError if it still holds the failure's text.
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
// begin and end only count; one worker goroutine makes the platform calls
// (JNI, then a WifiManager binder call), one at a time, and retries a
// failed one. So a binder call that hangs holds up neither a session nor
// state() (info()), which reads the last outcome under mu. The worker
// logs and reports outside mu: the callbacks take other locks
// (driverError's), and mu is never held while they run.
type multicastLock struct {
	mu        sync.Mutex // guards everything below
	layer     lockLayer
	every     time.Duration // the retry interval
	logf      func(string, ...any)
	failed    func(error)  // a failed acquire or release, on every failed call
	recovered func(string) // a call went through after a failure with this text
	sessions  int
	held      bool
	status    string
	failText  string // the last layer call's failure while it is retried (not "unavailable")
	reported  string // the failure text last logged; "" lets the next one be logged
	running   bool   // the worker runs
	dirty     bool   // the sessions changed since the worker last looked
	wake      chan struct{}
}

func newMulticastLock(layer lockLayer, logf func(string, ...any), failed func(error), recovered func(string)) *multicastLock {
	return &multicastLock{layer: layer, every: lockRetryEvery, logf: logf, failed: failed, recovered: recovered,
		status: lockReleased, wake: make(chan struct{}, 1)}
}

// begin is called when a browse session starts: the lock is acquired
// unless it is held. It does not wait for the platform call.
func (l *multicastLock) begin() {
	l.mu.Lock()
	if l.sessions == 0 {
		// A first session: its failures are news, even with the text the
		// last session's was logged with.
		l.reported = ""
	}
	l.sessions++
	l.kickLocked()
	l.mu.Unlock()
}

// end is called when a browse session ends: the last one releases. It
// does not wait for the platform call.
func (l *multicastLock) end() {
	l.mu.Lock()
	if l.sessions > 0 {
		l.sessions--
	}
	l.kickLocked()
	l.mu.Unlock()
}

// kickLocked has the worker look at the sessions again, starting it when
// it does not run. Called with mu held.
func (l *multicastLock) kickLocked() {
	l.dirty = true
	select {
	case l.wake <- struct{}{}:
	default:
	}
	if !l.running {
		l.running = true
		go l.run()
	}
}

// run is the worker: it syncs while the sessions change and, after a
// failure, every l.every (or at once when the sessions change), and exits
// when the platform lock is where the sessions want it. The exit is
// decided under mu, where kickLocked decides whether to start one, so a
// change is never left without a worker.
func (l *multicastLock) run() {
	for {
		l.mu.Lock()
		if !l.dirty && l.failText == "" {
			l.running = false
			l.mu.Unlock()
			return
		}
		l.dirty = false
		// The wake token of the changes just taken in goes with them
		// (both are set under mu): left in the channel, it would end the
		// wait after this sync at once, and a failed call would be retried
		// back to back. A change after this point sends a token anew.
		select {
		case <-l.wake:
		default:
		}
		every := l.every
		l.mu.Unlock()
		if l.sync() {
			select {
			case <-l.wake:
			case <-time.After(every):
			}
		}
	}
}

// sync makes at most one layer call to bring the platform lock to what the
// sessions want (held while there is one), then logs and reports what
// changed, outside mu. It says whether the call failed and is to be
// retried; "unavailable" is not retried (nothing changes until the next
// session).
func (l *multicastLock) sync() (retry bool) {
	var logs []string
	var report error
	var cleared string
	defer func() {
		for _, line := range logs {
			l.logf("%s", line)
		}
		if report != nil && l.failed != nil {
			l.failed(report)
		}
		if cleared != "" && l.recovered != nil {
			l.recovered(cleared)
		}
	}()
	l.mu.Lock()
	want, held, layer := l.sessions > 0, l.held, l.layer
	if want == held {
		if l.failText != "" {
			// What failed is no longer wanted: an acquire whose sessions
			// all ended, or a release a new session no longer wants. The
			// next failure is logged afresh.
			l.failText, l.reported = "", ""
			l.status = lockReleased
			if held {
				l.status = lockHeld
			}
		}
		l.mu.Unlock()
		return false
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
	failed := l.failText
	l.failText = ""
	var un errLockUnavailable
	switch {
	case err == nil:
		l.held = want
		l.status = lockReleased
		if want {
			l.status = lockHeld
		}
		if failed != "" {
			logs = append(logs, "multicast lock "+l.status+" after a failure")
			cleared, l.reported = failed, ""
		}
		return false
	case errors.As(err, &un):
		l.reported = ""
		l.status = "unavailable: " + un.reason
		logs = append(logs, "multicast lock "+l.status)
		return false
	case want:
		l.status = "failed: " + err.Error()
		err = errors.New("multicast lock acquire: " + err.Error())
		if err.Error() != l.reported {
			logs = append(logs, fmt.Sprintf("multicast lock %s (retried every %v)", l.status, l.every))
		}
	default:
		// The platform lock is still held, and the status says so.
		l.status = lockHeld
		err = errors.New("multicast lock release: " + err.Error())
		if err.Error() != l.reported {
			logs = append(logs, fmt.Sprintf("multicast lock release failed, still held (retried every %v): %v", l.every, err))
		}
	}
	l.failText = err.Error()
	// Noted on every failure (driverError holds it again after the probe
	// cleared it), logged once per text: a retry that fails the same way
	// every 5 s says nothing new.
	l.reported = err.Error()
	report = err
	return true
}

// failure is the failure being retried ("multicast lock acquire: …" or
// "… release: …"), or "": the probe keeps it in driverError when it
// clears the rest.
func (l *multicastLock) failure() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.failText
}

// state is info().p2p.multicastLock.
func (l *multicastLock) state() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.status
}
