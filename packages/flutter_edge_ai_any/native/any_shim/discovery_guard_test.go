package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// The Android discovery code must never enumerate interfaces through Go's
// net package: every such call binds a NETLINK_ROUTE socket, which an
// Android app may not do (Android 11+), so it fails with "netlinkrib:
// permission denied" there. The table comes from getifaddrs (iftable.go).
func TestAndroidDiscoveryAvoidsNetlink(t *testing.T) {
	files, _ := filepath.Glob("mdns/*.go")
	files = append(files, "iftable.go", "discovery_mdns.go", "discovery_android.go")
	more, _ := filepath.Glob("mcastlock*.go")
	files = append(files, more...)
	forbidden := regexp.MustCompile(`net\.Interfaces\(|net\.InterfaceByIndex|net\.InterfaceByName|net\.InterfaceAddrs|\.Addrs\(\)|\.MulticastAddrs\(|netlink|SetInterfaceProvider`)
	checked := 0
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		b, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		checked++
		for i, line := range strings.Split(string(b), "\n") {
			code := line
			if j := strings.Index(code, "//"); j >= 0 {
				code = code[:j] // comments may name what is avoided
			}
			if forbidden.MatchString(code) {
				t.Errorf("%s:%d reaches netlink: %s", f, i+1, strings.TrimSpace(line))
			}
		}
	}
	if checked < 8 {
		t.Fatalf("checked %d files: the list lost the driver", checked)
	}
}
