package main

import (
	"errors"
	"fmt"
	"runtime"
	"strings"
	"sync"
	"testing"
)

// fakeLockLayer records calls and fails on demand.
type fakeLockLayer struct {
	mu                     sync.Mutex
	acquires, releases     int
	acquireErr, releaseErr error
	held                   bool
}

func (f *fakeLockLayer) acquire() error {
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
	f.mu.Lock()
	defer f.mu.Unlock()
	f.releases++
	if f.releaseErr != nil {
		return f.releaseErr
	}
	f.held = false
	return nil
}

func TestMulticastLockStates(t *testing.T) {
	var logs []string
	logf := func(f string, a ...any) { logs = append(logs, fmt.Sprintf(f, a...)) }
	f := &fakeLockLayer{}
	l := newMulticastLock(f, logf)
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

	// Unavailable (no JavaVM below API 31) and failed (SecurityException
	// without the permission) are reported with the reason and a log line,
	// and the next session tries again.
	f.acquireErr = errLockUnavailable{reason: "no JNI_GetCreatedJavaVMs (API < 31)"}
	l.begin()
	if l.state() != "unavailable: no JNI_GetCreatedJavaVMs (API < 31)" {
		t.Fatalf("unavailable: %q", l.state())
	}
	l.end()
	if f.releases != 2 {
		t.Fatal("released a lock it never held")
	}
	f.acquireErr = errors.New("acquire(): java.lang.SecurityException: WifiService: Neither user 10123 nor current process has android.permission.CHANGE_WIFI_MULTICAST_STATE.")
	l.begin()
	if !strings.HasPrefix(l.state(), "failed: acquire(): java.lang.SecurityException") {
		t.Fatalf("failed: %q", l.state())
	}
	l.end()
	f.acquireErr = nil
	l.begin()
	if l.state() != "held" {
		t.Fatalf("not re-acquired after a failure: %q", l.state())
	}

	// A failed release is reported and retried at the next session's end.
	f.releaseErr = errors.New("release(): boom")
	l.end()
	if l.state() != "failed: release: release(): boom" {
		t.Fatalf("release failure: %q", l.state())
	}
	f.releaseErr = nil
	l.begin()
	l.end()
	if l.state() != "released" || f.held {
		t.Fatalf("release not retried: %q", l.state())
	}
	if len(logs) != 3 {
		t.Fatalf("log lines %v, want one per failure", logs)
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
	if l.state() != "unavailable: not Android" {
		t.Fatalf("%q", l.state())
	}
}
