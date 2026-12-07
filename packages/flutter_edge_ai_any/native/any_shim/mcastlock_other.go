//go:build !android

package main

// Only Android has a Wi-Fi multicast filter to lift.
type noLockLayer struct{}

func (noLockLayer) acquire() error { return errLockUnavailable{reason: "not Android"} }
func (noLockLayer) release() error { return nil }

var platformLockLayer lockLayer = noLockLayer{}
