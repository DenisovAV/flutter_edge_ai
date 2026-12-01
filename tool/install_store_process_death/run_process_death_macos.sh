#!/usr/bin/env bash
# macOS variant of run_process_death.sh, for hosts where `flutter test -d
# macos` cannot attach to the app it launches: builds each phase with
# `flutter build macos -t` and runs the executable directly, reading the
# PD_RESULT line from its output.
# Usage: tool/install_store_process_death/run_process_death_macos.sh <kill point>...
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
app=build/macos/Build/Products/Profile/install_store_process_death.app/Contents/MacOS/install_store_process_death
run() {
  flutter build macos --profile -t integration_test/process_death_test.dart "$@" >/dev/null || return 1
  "$app" > run.log 2>&1 &
  local p=$!
  for _ in $(seq 1 60); do
    kill -0 "$p" 2>/dev/null || break
    grep -q 'PD_RESULT\|All tests passed\|Some tests failed' run.log && break
    sleep 1
  done
  kill "$p" 2>/dev/null; wait "$p" 2>/dev/null
  grep -E 'PD |PD_RESULT|Expected|Actual' run.log
}
rc=0
for k in "$@"; do
  echo "==> kill point $k on macos"
  run --dart-define=PD_PHASE=kill --dart-define=PD_KILL_AT="$k"
  run --dart-define=PD_PHASE=verify | tee verify.log
  grep -q 'converged=true clean=true' verify.log || { echo "::error::kill point $k"; rc=1; }
done
rm -f run.log verify.log
exit $rc
