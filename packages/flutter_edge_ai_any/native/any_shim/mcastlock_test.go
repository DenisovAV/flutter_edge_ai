package main

import (
	"errors"
	"fmt"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeLockLayer records calls and fails on demand; gate, when set, holds
// every call until it is closed.
type fakeLockLayer struct {
	mu                     sync.Mutex
	acquires, releases     int
	acquireErr, releaseErr error
	held                   bool
	gate                   chan struct{}
}

func (f *fakeLockLayer) wait() {
	f.mu.Lock()
	g := f.gate
	f.mu.Unlock()
	if g != nil {
		<-g
	}
}

func (f *fakeLockLayer) acquire() error {
	f.wait()
	f.mu.Lock()
	defer f.mu.Unlock()
	f.acquires++
	if f.acquireErr != nil {
		return f.acquireErr
	}
	f.held = true
	return nil
}

func (f *fakeLockLayer) release() error {
	f.wait()
	f.mu.Lock()
	defer f.mu.Unlock()
	f.releases++
	if f.releaseErr != nil {
		return f.releaseErr
	}
	f.held = false
	return nil
}

func (f *fakeLockLayer) set(acquireErr, releaseErr error) {
	f.mu.Lock()
	f.acquireErr, f.releaseErr = acquireErr, releaseErr
	f.mu.Unlock()
}

func (f *fakeLockLayer) isHeld() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.held
}

// lockRecorder collects a lock's log lines and reported failures.
type lockRecorder struct {
	mu         sync.Mutex
	logs, errs []string
}

func (r *lockRecorder) logf(f string, a ...any) {
	r.mu.Lock()
	r.logs = append(r.logs, fmt.Sprintf(f, a...))
	r.mu.Unlock()
}

func (r *lockRecorder) failed(err error) {
	r.mu.Lock()
	r.errs = append(r.errs, err.Error())
	r.mu.Unlock()
}

func (r *lockRecorder) counts() (logs, errs int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.logs), len(r.errs)
}

func waitUntil(t *testing.T, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(time.Millisecond)
	}
}

func TestMulticastLockStates(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{}
	l := newMulticastLock(f, r.logf, r.failed)
	if l.state() != "released" {
		t.Fatalf("initial %q", l.state())
	}

	// Held for the session, released at its end; overlapping sessions
	// (two accounts) share one acquire and one release.
	l.begin()
	if l.state() != "held" || !f.held {
		t.Fatalf("in session: %q held=%v", l.state(), f.held)
	}
	l.begin()
	l.end()
	if l.state() != "held" || f.releases != 0 {
		t.Fatalf("released while a session runs: %q", l.state())
	}
	l.end()
	if l.state() != "released" || f.held || f.acquires != 1 || f.releases != 1 {
		t.Fatalf("after sessions: %q held=%v %d/%d", l.state(), f.held, f.acquires, f.releases)
	}

	// The next session acquires again.
	l.begin()
	if l.state() != "held" || f.acquires != 2 {
		t.Fatalf("second session: %q acquires %d", l.state(), f.acquires)
	}
	l.end()

	// Unavailable (no JavaVM below API 31) is reported with the reason and
	// a log line, is no failure, and the next session tries again.
	f.set(errLockUnavailable{reason: "no JNI_GetCreatedJavaVMs (API < 31)"}, nil)
	l.begin()
	if l.state() != "unavailable: no JNI_GetCreatedJavaVMs (API < 31)" {
		t.Fatalf("unavailable: %q", l.state())
	}
	l.end()
	if f.releases != 2 {
		t.Fatal("released a lock it never held")
	}
	if logs, errs := r.counts(); logs != 1 || errs != 0 {
		t.Fatalf("unavailable: %d log lines, %d failures", logs, errs)
	}
	f.set(nil, nil)
	l.begin()
	if l.state() != "held" {
		t.Fatalf("not acquired after unavailable: %q", l.state())
	}
	l.end()
	if l.state() != "released" {
		t.Fatalf("%q", l.state())
	}
}

// Off Android the lock is unavailable, saying why.
func TestMulticastLockOffAndroid(t *testing.T) {
	if runtime.GOOS == "android" {
		t.Skip("android")
	}
	l := newMulticastLock(platformLockLayer, func(string, ...any) {}, nil)
	l.begin()
	defer l.end()
	if l.state() != "unavailable: not Android" {
		t.Fatalf("%q", l.state())
	}
}

// A failed acquire is retried every lockRetryEvery while the session runs;
// a failed release leaves the status "held" (it is) and is retried until
// it goes through, with no session to trigger it. Each failure reaches
// the failure callback (driverError) and the log.
func TestMulticastLockRetries(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{}
	l := newMulticastLock(f, r.logf, r.failed)
	l.every = 10 * time.Millisecond

	f.set(errors.New("acquire(): java.lang.SecurityException: WifiService: Neither user 10123 nor current process has android.permission.CHANGE_WIFI_MULTICAST_STATE."), nil)
	l.begin()
	if !strings.HasPrefix(l.state(), "failed: acquire(): java.lang.SecurityException") {
		t.Fatalf("failed acquire: %q", l.state())
	}
	if _, errs := r.counts(); errs == 0 || !strings.HasPrefix(r.errs[0], "multicast lock acquire: ") {
		t.Fatalf("failure not reported: %v", r.errs)
	}
	f.set(nil, nil)
	waitUntil(t, "the acquire retried within the session", func() bool { return l.state() == "held" && f.isHeld() })

	f.set(nil, errors.New("release(): boom"))
	l.end()
	if l.state() != "held" || !f.isHeld() {
		t.Fatalf("after a failed release: %q held=%v", l.state(), f.isHeld())
	}
	r.mu.Lock()
	last := r.errs[len(r.errs)-1]
	r.mu.Unlock()
	if last != "multicast lock release: release(): boom" {
		t.Fatalf("release failure reported as %q", last)
	}
	f.set(nil, nil)
	waitUntil(t, "the release retried without a session", func() bool { return l.state() == "released" && !f.isHeld() })
	waitUntil(t, "the retry loop ends", func() bool { l.mu.Lock(); defer l.mu.Unlock(); return !l.retrying })

	// An acquire that fails and whose session ends: released, loop ends.
	f.set(errors.New("acquire(): boom"), nil)
	l.begin()
	l.end()
	if l.state() != "released" {
		t.Fatalf("acquire failed, session over: %q", l.state())
	}
	waitUntil(t, "the retry loop ends", func() bool { l.mu.Lock(); defer l.mu.Unlock(); return !l.retrying })
	acq := f.acquires
	time.Sleep(5 * l.every)
	if f.acquires != acq {
		t.Fatal("acquired with no session")
	}
}

// state() is a quick read: a WifiManager call that takes its time does not
// hold info() up.
func TestMulticastLockStateDoesNotWait(t *testing.T) {
	f := &fakeLockLayer{gate: make(chan struct{})}
	l := newMulticastLock(f, func(string, ...any) {}, nil)
	done := make(chan struct{})
	go func() { l.begin(); close(done) }()
	time.Sleep(10 * time.Millisecond) // begin is inside the layer call
	read := make(chan string, 1)
	go func() { read <- l.state() }()
	select {
	case s := <-read:
		if s != "released" {
			t.Fatalf("state %q during the acquire", s)
		}
	case <-time.After(time.Second):
		t.Fatal("state() waited for the layer call")
	}
	close(f.gate)
	<-done
	if l.state() != "held" {
		t.Fatalf("%q", l.state())
	}
	l.end()
}
