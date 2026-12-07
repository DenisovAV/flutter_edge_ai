//go:build !ios && !android

package main

import (
	"fmt"
	"os"
)

func platformLog(msg string) { fmt.Fprintln(os.Stderr, msg) }

// discoveryPlatformLog: off Android the SDK's logger is where the
// discovery warnings go (discoveryWarn), so nothing more here.
func discoveryPlatformLog(string) {}
