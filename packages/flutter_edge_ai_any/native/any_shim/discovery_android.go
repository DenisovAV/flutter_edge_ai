//go:build android

package main

// Placeholder until the android driver lands: the SDK's own driver.

func platformInstallDiscovery() {}

func platformDiscoveryName() string { return "sdk" }

func platformDiscoveryInfo() map[string]any { return nil }

func platformCheckServiceName(string) error { return nil }
