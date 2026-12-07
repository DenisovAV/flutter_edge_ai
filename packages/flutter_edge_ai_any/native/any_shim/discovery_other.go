//go:build !darwin && !android

package main

// Linux and Windows keep the SDK's own mDNS driver (brutella/dnssd):
// net.Interfaces works there.

func platformInstallDiscovery() {}

func platformDiscoveryName() string { return "sdk" }

func platformDiscoveryInfo() map[string]any { return nil }

func platformCheckServiceName(string) error { return nil }
