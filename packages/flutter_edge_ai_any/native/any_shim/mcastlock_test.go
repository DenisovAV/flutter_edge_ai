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
	entered                int         // calls that reached the layer, gated or not
	at                     []time.Time // when each call reached the layer
}

func (f *fakeLockLayer) wait() {
	f.mu.Lock()
	g := f.gate
	f.entered++
	f.at = append(f.at, time.Now())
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

// lockRecorder collects a lock's log lines.
type lockRecorder struct {
	mu   sync.Mutex
	logs []string
}

func (r *lockRecorder) logf(f string, a ...any) {
	r.mu.Lock()
	r.logs = append(r.logs, fmt.Sprintf(f, a...))
	r.mu.Unlock()
}

func (r *lockRecorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.logs)
}

func (r *lockRecorder) last() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.logs) == 0 {
		return ""
	}
	return r.logs[len(r.logs)-1]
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
	l := newMulticastLock(f, r.logf)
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
	if logs := r.count(); logs != 1 {
		t.Fatalf("unavailable: %d log lines", logs)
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
	l := newMulticastLock(platformLockLayer, func(string, ...any) {})
	l.begin()
	defer l.end()
	idle(t, l)
	if l.state() != "unavailable: not Android" {
		t.Fatalf("%q", l.state())
	}
}

// A failed acquire is retried every lockRetryEvery while the session runs,
// and the status reads "failed: <reason>" until a retry goes through; a
// failed release leaves the status "held" (it is) and is retried until
// it goes through, with no session to trigger it. Each failure is logged.
func TestMulticastLockRetries(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{}
	l := newMulticastLock(f, r.logf)
	l.every = 10 * time.Millisecond

	f.set(errors.New("acquire(): java.lang.SecurityException: WifiService: Neither user 10123 nor current process has android.permission.CHANGE_WIFI_MULTICAST_STATE."), nil)
	l.begin()
	waitUntil(t, "the failure", func() bool { return strings.HasPrefix(l.state(), "failed: acquire(): java.lang.SecurityException") })
	waitUntil(t, "the failure logged", func() bool {
		return strings.HasPrefix(r.last(), "multicast lock failed: acquire(): java.lang.SecurityException")
	})
	n := f.calls()
	waitUntil(t, "retries", func() bool { return f.calls() >= n+2 })
	if !strings.HasPrefix(l.state(), "failed: ") {
		t.Fatalf("state %q while the acquire is still retried", l.state())
	}
	f.set(nil, nil)
	waitUntil(t, "the acquire retried within the session", func() bool { return l.state() == "held" && f.isHeld() })

	f.set(nil, errors.New("release(): boom"))
	l.end()
	waitUntil(t, "the release failure logged", func() bool { return strings.Contains(r.last(), "multicast lock release: release(): boom") })
	if l.state() != "held" || !f.isHeld() {
		t.Fatalf("after a failed release: %q held=%v", l.state(), f.isHeld())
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
	l := newMulticastLock(f, func(string, ...any) {})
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

// A failure is logged once per text, not on every retry, and again when
// its text changes; a call that goes through afterwards is logged once.
// The log callback runs without the lock's mutex: one that reads state()
// does not deadlock.
func TestMulticastLockReporting(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{acquireErr: errors.New("acquire(): boom")}
	var l *multicastLock
	l = newMulticastLock(f, func(format string, a ...any) { _ = l.state(); r.logf(format, a...) })
	l.every = 5 * time.Millisecond
	l.begin()
	waitUntil(t, "retries", func() bool { return f.calls() >= 6 })
	if logs := r.count(); logs != 1 {
		t.Fatalf("%d retries: %d log lines; want 1: %v", f.calls(), logs, r.logs)
	}
	f.set(errors.New("acquire(): other"), nil)
	n := f.calls()
	waitUntil(t, "retries", func() bool { return f.calls() >= n+4 })
	if logs := r.count(); logs != 2 || !strings.HasPrefix(r.last(), "multicast lock failed: acquire(): other") {
		t.Fatalf("after a new text: %v", r.logs)
	}
	f.set(nil, nil)
	waitUntil(t, "held", func() bool { return l.state() == "held" })
	waitUntil(t, "the recovery logged", func() bool { return r.last() == "multicast lock held after a failure" })
	l.end()
	idle(t, l)
	if logs := r.count(); logs != 3 {
		t.Fatalf("log %v; want nothing for a release that never failed", r.logs)
	}
}

// The lock's failure is logged afresh for each run of sessions (a first
// session after none ran), even with the text the last run logged; within
// a run the same failure retried is not logged again, and the status
// reads "failed: …" throughout.
func TestMulticastLockLogsAgainForNewSessions(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{acquireErr: errors.New("acquire(): X")}
	l := newMulticastLock(f, r.logf)
	l.every = 5 * time.Millisecond

	l.begin()
	waitUntil(t, "the failure logged", func() bool { return r.count() == 1 })
	l.end()
	idle(t, l)
	if l.state() != "released" {
		t.Fatalf("state %q with no session", l.state())
	}
	l.begin()
	waitUntil(t, "the failure logged again", func() bool { return r.count() == 2 })
	n := f.calls()
	waitUntil(t, "retries", func() bool { return f.calls() >= n+3 })
	if logs := r.count(); logs != 2 {
		t.Fatalf("%d log lines for retries failing the same way: %v", logs, r.logs)
	}
	if l.state() != "failed: acquire(): X" {
		t.Fatalf("state %q", l.state())
	}
	f.set(nil, nil)
	waitUntil(t, "held", func() bool { return l.state() == "held" })
	l.end()
	idle(t, l)
}

// A session that ends and a new one that starts while the worker is still
// in a failing call (it never sees the lock unwanted): the new session's
// failure is logged although its text is the one the last session logged.
func TestMulticastLockFirstSessionLogsAgain(t *testing.T) {
	var r lockRecorder
	f := &fakeLockLayer{acquireErr: errors.New("acquire(): X")}
	l := newMulticastLock(f, r.logf)
	l.every = 5 * time.Millisecond
	l.begin()
	waitUntil(t, "the failure", func() bool { return strings.HasPrefix(l.state(), "failed: ") })
	gate := make(chan struct{})
	f.mu.Lock()
	f.gate = gate
	in := f.entered
	f.mu.Unlock()
	waitUntil(t, "a retry inside the layer", func() bool { f.mu.Lock(); defer f.mu.Unlock(); return f.entered > in })
	logs := r.count()
	l.end()
	l.begin()
	f.mu.Lock()
	f.gate = nil
	f.mu.Unlock()
	close(gate)
	waitUntil(t, "two more retries", func() bool { return f.calls() >= in+3 })
	if n := r.count(); n != logs+1 {
		t.Fatalf("%d log lines after a new first session, want 1: %v", n-logs, r.logs)
	}
	f.set(nil, nil)
	waitUntil(t, "held", func() bool { return l.state() == "held" })
	l.end()
	idle(t, l)
}

// The session change that started the worker is not taken for a later
// one: the first retry of a failed acquire waits the retry interval
// instead of following the failed call at once (two binder calls back to
// back). A later session change still retries at once.
func TestMulticastLockFirstRetryWaits(t *testing.T) {
	f := &fakeLockLayer{acquireErr: errors.New("acquire(): X")}
	l := newMulticastLock(f, func(string, ...any) {})
	l.every = 200 * time.Millisecond
	l.begin()
	waitUntil(t, "two calls", func() bool { return f.calls() >= 2 })
	f.mu.Lock()
	gap := f.at[1].Sub(f.at[0])
	f.mu.Unlock()
	if gap < l.every/2 {
		t.Fatalf("first retry %v after the failed call, want about %v", gap, l.every)
	}
	// A second session while the worker waits: retried at once.
	n := f.calls()
	start := time.Now()
	l.begin()
	waitUntil(t, "the retry", func() bool { return f.calls() > n })
	if d := time.Since(start); d >= l.every/2 {
		t.Fatalf("a session change retried after %v", d)
	}
	l.end()
	l.end()
	idle(t, l)
}
