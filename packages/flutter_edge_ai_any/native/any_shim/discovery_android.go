//go:build android

package main

// Android: our Go mDNS driver (discovery_mdns.go). The SDK's own driver
// finds no interface in an app (netlink is denied from Android 11).

func platformInstallDiscovery() { installMDNSDiscovery() }

func platformDiscoveryName() string { return "android-mdns" }

func platformDiscoveryInfo() map[string]any { return mdnsDiscoveryInfo() }

func platformCheckServiceName(string) error { return nil }
