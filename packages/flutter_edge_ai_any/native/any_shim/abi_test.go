package main

import (
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"
)

func readHeader(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("include/any_shim.h")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestAbiVersionMatchesHeader(t *testing.T) {
	if abiVersion != 5 {
		t.Fatalf("abiVersion %d: this test file is written for ABI 5", abiVersion)
	}
	m := regexp.MustCompile(`#define ANY_SHIM_ABI_VERSION (\d+)`).FindStringSubmatch(readHeader(t))
	if m == nil {
		t.Fatal("ANY_SHIM_ABI_VERSION not in the header")
	}
	if m[1] != strconv.Itoa(abiVersion) {
		t.Fatalf("header ABI %s, Go abiVersion %d", m[1], abiVersion)
	}
}

// any_shim_version() names the ABI (5, native-any-v0.8.3) and the tree's
// shimVersion: the SDK version, a letter per later build, and -dev between
// releases (0.8.3, 0.8.3-a, 0.8.3-a-dev), so moving to -dev after a release
// does not touch this test.
func TestVersionInfoNamesAbiAndTag(t *testing.T) {
	v := versionInfo()
	if v["abi"] != 5 || v["shim"] != shimVersion {
		t.Fatalf("version: abi %v shim %v, want 5 and %s", v["abi"], v["shim"], shimVersion)
	}
	if !regexp.MustCompile(`^\d+\.\d+\.\d+(-[a-z])?(-dev)?$`).MatchString(shimVersion) {
		t.Fatalf("shimVersion %q is not <sdk version>[-<letter>][-dev]", shimVersion)
	}
	// The version names the SDK the library is built on (go.mod).
	mod, err := os.ReadFile("go.mod")
	if err != nil {
		t.Fatal(err)
	}
	if regexp.MustCompile(`(?m)^\s*replace\b.*any-sync-sdk|any-sync-sdk.*=>`).Match(mod) {
		t.Fatal("go.mod replaces github.com/anyproto/any-sync-sdk: the version would name another SDK")
	}
	all := regexp.MustCompile(`(?m)^\s*(?:require\s+)?github\.com/anyproto/any-sync-sdk v(\d+\.\d+\.\d+)\s*$`).FindAllSubmatch(mod, -1)
	if len(all) != 1 {
		t.Fatalf("go.mod's any-sync-sdk requirement is not one plain vX.Y.Z release (%d found)", len(all))
	}
	m := all[0]
	if sdk := string(m[1]); shimVersion != sdk && !strings.HasPrefix(shimVersion, sdk+"-") {
		t.Fatalf("shimVersion %q is not built on any-sync-sdk v%s (go.mod): it starts with the SDK version", shimVersion, sdk)
	}
}

func TestStatusCodesMatchHeader(t *testing.T) {
	want := map[string]int{
		"ANY_SHIM_OK": codeOK, "ANY_SHIM_ERR_INVALID_ARGUMENT": codeInvalidArgument,
		"ANY_SHIM_ERR_NOT_FOUND": codeNotFound, "ANY_SHIM_ERR_DELETED": codeDeleted,
		"ANY_SHIM_ERR_CLOSED": codeClosed, "ANY_SHIM_ERR_TIMEOUT": codeTimeout,
		"ANY_SHIM_ERR_REFUSED": codeRefused, "ANY_SHIM_ERR_INTERNAL": codeInternal,
		"ANY_SHIM_ERR_PANIC": codePanic, "ANY_SHIM_ERR_CONFLICT": codeConflict,
		"ANY_SHIM_ERR_CORRUPT": codeCorrupt, "ANY_SHIM_ERR_KEY_MISMATCH": codeKeyMismatch,
		"ANY_SHIM_ERR_BUSY": codeBusy, "ANY_SHIM_ERR_PENDING": codePending,
		"ANY_SHIM_ERR_KEY_MISSING": codeKeyMissing, "ANY_SHIM_ERR_IO": codeIO,
		"ANY_SHIM_ERR_NOT_SYNCED": codeNotSynced,
	}
	got := map[string]int{}
	for _, m := range regexp.MustCompile(`#define (ANY_SHIM_(?:OK|ERR_[A-Z_]+)) (\d+)`).FindAllStringSubmatch(readHeader(t), -1) {
		n, _ := strconv.Atoi(m[2])
		got[m[1]] = n
	}
	if len(got) != len(want) {
		t.Fatalf("header has %d status codes, Go %d: %v", len(got), len(want), got)
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: header %d, Go %d", k, got[k], v)
		}
	}
}

// Every function the header declares is exported by the Go code, and
// nothing else is. (cgo already refuses a signature that differs.)
func TestExportsMatchHeader(t *testing.T) {
	declared := regexp.MustCompile(`(?m)^(?:any_shim_status|uint32_t|void) (any_shim_[a-z0-9_]+)\(`).FindAllStringSubmatch(readHeader(t), -1)
	var h []string
	for _, m := range declared {
		h = append(h, m[1])
	}
	files, _ := os.ReadDir(".")
	var g []string
	re := regexp.MustCompile(`(?m)^//export (any_shim_[a-z0-9_]+)\r?$`) // CRLF on a Windows checkout
	for _, f := range files {
		if f.IsDir() || !regexp.MustCompile(`^[a-z_]+\.go$`).MatchString(f.Name()) {
			continue
		}
		b, _ := os.ReadFile(f.Name())
		for _, m := range re.FindAllStringSubmatch(string(b), -1) {
			g = append(g, m[1])
		}
	}
	sort.Strings(h)
	sort.Strings(g)
	if len(h) == 0 || strconv.Quote(joinLines(h)) != strconv.Quote(joinLines(g)) {
		t.Fatalf("header declares\n%v\nGo exports\n%v", h, g)
	}
	// The release gate (check_exports.py) carries the same list.
	b, err := os.ReadFile("check_exports.py")
	if err != nil {
		t.Fatal(err)
	}
	var py []string
	for _, m := range regexp.MustCompile(`"(any_shim_[a-z0-9_]+)"`).FindAllStringSubmatch(string(b), -1) {
		py = append(py, m[1])
	}
	sort.Strings(py)
	if joinLines(py) != joinLines(h) {
		t.Fatalf("check_exports.py lists\n%v\nheader declares\n%v", py, h)
	}
}

func joinLines(s []string) string {
	out := ""
	for _, x := range s {
		out += x + "\n"
	}
	return out
}
