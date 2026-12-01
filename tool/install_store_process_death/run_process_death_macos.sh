#!/usr/bin/env bash
# macOS variant of run_process_death.sh, for hosts where `flutter test -d
# macos` cannot attach to the app it starts: builds each phase with
# `flutter build macos --profile -t` and runs the executable directly,
# reading the PD_ lines from its output. Same checks; the v2 root must be
# excluded from Time Machine (`tmutil isexcluded`).
# Usage: tool/install_store_process_death/run_process_death_macos.sh <scenario> <kill point>...
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
scenario="$1"; shift
app=build/macos/Build/Products/Profile/install_store_process_death.app/Contents/MacOS/install_store_process_death
log="$(mktemp)"
run() {
  flutter build macos --profile -t integration_test/process_death_test.dart "$@" >/dev/null || return 1
  "$app" >"$log" 2>&1 &
  local p=$!
  for _ in $(seq 1 90); do
    kill -0 "$p" 2>/dev/null || break
    grep -q 'PD_RESULT\|All tests passed\|Some tests failed' "$log" && break
    sleep 1
  done
  sleep 1
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null
  cat "$log"
}
rc=0
for k in "$@"; do
  echo "==> $scenario, kill point $k on macos"
  out="$(run --dart-define=PD_PHASE=kill --dart-define=PD_SCENARIO="$scenario" --dart-define=PD_KILL_AT="$k")"
  grep -E 'PD killing|PD_RESULT' <<<"$out" || true
  if grep -q 'PD_RESULT no kill' <<<"$out"; then
    echo "::error::kill point $k is past the last write of $scenario"; rc=1; continue
  fi
  out="$(run --dart-define=PD_PHASE=verify)"
  grep -E 'PD_RESULT|PD_ROOT|PD_DIFF|Expected|Actual' <<<"$out"
  if grep -q 'v2 root) failed' <<<"$out"; then
    echo "::error::kill point $k: the v2 root failed to open"; rc=1
  fi
  if ! grep -q 'PD_RESULT.*converged=true clean=true' <<<"$out"; then
    echo "::error::kill point $k: verify failed"; rc=1
  fi
  root="$(sed -n 's/^.*PD_ROOT //p' <<<"$out" | head -1)"
  if [[ "$(tmutil isexcluded "$root" 2>&1)" != *"[Excluded]"* ]]; then
    echo "::error::the v2 root '$root' is not excluded from backup"; rc=1
  fi
  run --dart-define=PD_PHASE=cleanup | grep -E 'PD_RESULT' || true
done
rm -f "$log"
exit $rc
