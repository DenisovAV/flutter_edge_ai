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

func (f *fakeLockLayer) calls() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.acquires + f.releases
}

func (f *fakeLockLayer) isHeld() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.held
}

// lockRecorder collects a lock's log lines, reported failures and
// recoveries.
type lockRecorder struct {
	mu                sync.Mutex
	logs, errs, recov []string
}

func (r *lockRecorder) recovered(text string) {
	r.mu.Lock()
	r.recov = append(r.recov, text)
	r.mu.Unlock()
}

func (r *lockRecorder) err(i int) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.errs[i]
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

// idle waits until the lock's worker has nothing left to do.
func idle(t *testing.T, l *multicastLock) {
	t.Helper()
	waitUntil(t, "the lock's worker to finish", func() bool { l.mu.Lock(); defer l.mu.Unlock(); return !l.running })
}

func TestMulticastLockStates(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{}
	l := newMulticastLock(f, r.logf, r.failed, r.recovered)
	if l.state() != "released" {
		t.Fatalf("initial %q", l.state())
	}

	// Held for the session, released at its end; overlapping sessions
	// (two accounts) share one acquire and one release.
	l.begin()
	idle(t, l)
	if l.state() != "held" || !f.isHeld() {
		t.Fatalf("in session: %q held=%v", l.state(), f.isHeld())
	}
	l.begin()
	l.end()
	idle(t, l)
	if l.state() != "held" || f.releases != 0 {
		t.Fatalf("released while a session runs: %q", l.state())
	}
	l.end()
	idle(t, l)
	if l.state() != "released" || f.isHeld() || f.acquires != 1 || f.releases != 1 {
		t.Fatalf("after sessions: %q held=%v %d/%d", l.state(), f.isHeld(), f.acquires, f.releases)
	}

	// The next session acquires again.
	l.begin()
	idle(t, l)
	if l.state() != "held" || f.acquires != 2 {
		t.Fatalf("second session: %q acquires %d", l.state(), f.acquires)
	}
	l.end()
	idle(t, l)

	// Unavailable (no JavaVM below API 31) is reported with the reason and
	// a log line, is no failure, and the next session tries again.
	f.set(errLockUnavailable{reason: "no JNI_GetCreatedJavaVMs (API < 31)"}, nil)
	l.begin()
	idle(t, l)
	if l.state() != "unavailable: no JNI_GetCreatedJavaVMs (API < 31)" {
		t.Fatalf("unavailable: %q", l.state())
	}
	l.end()
	idle(t, l)
	if f.releases != 2 {
		t.Fatal("released a lock it never held")
	}
	if logs, errs := r.counts(); logs != 1 || errs != 0 {
		t.Fatalf("unavailable: %d log lines, %d failures", logs, errs)
	}
	f.set(nil, nil)
	l.begin()
	idle(t, l)
	if l.state() != "held" {
		t.Fatalf("not acquired after unavailable: %q", l.state())
	}
	l.end()
	idle(t, l)
	if l.state() != "released" {
		t.Fatalf("%q", l.state())
	}
}

// Off Android the lock is unavailable, saying why.
func TestMulticastLockOffAndroid(t *testing.T) {
	if runtime.GOOS == "android" {
		t.Skip("android")
	}
	l := newMulticastLock(platformLockLayer, func(string, ...any) {}, nil, nil)
	l.begin()
	defer l.end()
	idle(t, l)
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
	l := newMulticastLock(f, r.logf, r.failed, r.recovered)
	l.every = 10 * time.Millisecond

	f.set(errors.New("acquire(): java.lang.SecurityException: WifiService: Neither user 10123 nor current process has android.permission.CHANGE_WIFI_MULTICAST_STATE."), nil)
	l.begin()
	waitUntil(t, "the failure", func() bool { return strings.HasPrefix(l.state(), "failed: acquire(): java.lang.SecurityException") })
	waitUntil(t, "the failure reported", func() bool { _, errs := r.counts(); return errs > 0 })
	if !strings.HasPrefix(r.err(0), "multicast lock acquire: ") {
		t.Fatalf("failure reported as %q", r.err(0))
	}
	f.set(nil, nil)
	waitUntil(t, "the acquire retried within the session", func() bool { return l.state() == "held" && f.isHeld() })

	f.set(nil, errors.New("release(): boom"))
	l.end()
	waitUntil(t, "the release failure reported", func() bool { _, errs := r.counts(); return errs == 2 })
	if l.state() != "held" || !f.isHeld() {
		t.Fatalf("after a failed release: %q held=%v", l.state(), f.isHeld())
	}
	if last := r.err(1); last != "multicast lock release: release(): boom" {
		t.Fatalf("release failure reported as %q", last)
	}
	f.set(nil, nil)
	waitUntil(t, "the release retried without a session", func() bool { return l.state() == "released" && !f.isHeld() })
	idle(t, l)

	// An acquire that fails and whose session ends: released, worker ends.
	f.set(errors.New("acquire(): boom"), nil)
	l.begin()
	waitUntil(t, "the failure", func() bool { return strings.HasPrefix(l.state(), "failed: ") })
	l.end()
	idle(t, l)
	if l.state() != "released" {
		t.Fatalf("acquire failed, session over: %q", l.state())
	}
	acq := f.calls()
	time.Sleep(5 * l.every)
	if f.calls() != acq {
		t.Fatal("acquired with no session")
	}
}

// begin, end and state() do not wait for the platform: a WifiManager call
// that takes its time (a hung binder call) holds up neither a session's
// start or end nor info().
func TestMulticastLockDoesNotWait(t *testing.T) {
	f := &fakeLockLayer{gate: make(chan struct{})}
	l := newMulticastLock(f, func(string, ...any) {}, nil, nil)
	done := make(chan struct{})
	go func() {
		l.begin()
		l.end()
		l.begin()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("begin or end waited for the layer call")
	}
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
	waitUntil(t, "held", func() bool { return l.state() == "held" })
	l.end()
	idle(t, l)
	if l.state() != "released" || f.isHeld() {
		t.Fatalf("%q held=%v", l.state(), f.isHeld())
	}
}

// A failure is logged and reported once per text, not on every retry, and
// again when its text changes; a call that goes through afterwards reports
// the recovery with the text last reported (driverError is cleared when it
// still holds it). The callbacks run without the lock's mutex: one that
// reads state() does not deadlock.
func TestMulticastLockReporting(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{acquireErr: errors.New("acquire(): boom")}
	var l *multicastLock
	l = newMulticastLock(f,
		func(format string, a ...any) { _ = l.state(); r.logf(format, a...) },
		func(err error) { _ = l.state(); r.failed(err) },
		func(text string) { _ = l.state(); r.recovered(text) })
	l.every = 5 * time.Millisecond
	l.begin()
	waitUntil(t, "retries", func() bool { return f.calls() >= 6 })
	if logs, errs := r.counts(); logs != 1 || errs != 1 {
		t.Fatalf("%d retries: %d log lines, %d reports; want 1 and 1", f.calls(), logs, errs)
	}
	f.set(errors.New("acquire(): other"), nil)
	n := f.calls()
	waitUntil(t, "retries", func() bool { return f.calls() >= n+4 })
	if logs, errs := r.counts(); logs != 2 || errs != 2 || r.err(1) != "multicast lock acquire: acquire(): other" {
		t.Fatalf("after a new text: %d log lines, %v", logs, r.errs)
	}
	f.set(nil, nil)
	waitUntil(t, "held", func() bool { return l.state() == "held" })
	waitUntil(t, "the recovery", func() bool { r.mu.Lock(); defer r.mu.Unlock(); return len(r.recov) == 1 })
	if r.recov[0] != "multicast lock acquire: acquire(): other" {
		t.Fatalf("recovered %q", r.recov[0])
	}
	l.end()
	idle(t, l)
	if len(r.recov) != 1 {
		t.Fatalf("recoveries %v for a release that never failed", r.recov)
	}
}
