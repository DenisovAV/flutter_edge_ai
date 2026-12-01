#!/usr/bin/env bash
# Usage: tool/install_store_process_death/run_process_death.sh <device id> <kill point>...
# For each kill point: phase kill (the app SIGKILLs itself before that store
# write), then phase verify (prints PD_RESULT). Phase kill always "fails": its
# process dies; only phase verify's result counts.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
device="$1"; shift
flutter pub get >/dev/null
rc=0
for k in "$@"; do
  echo "==> kill point $k on $device"
  flutter test integration_test/process_death_test.dart -d "$device" \
    --dart-define=PD_PHASE=kill --dart-define=PD_KILL_AT="$k" 2>&1 |
    grep -E 'PD |PD_RESULT' || true
  out="$(flutter test integration_test/process_death_test.dart -d "$device" \
    --dart-define=PD_PHASE=verify 2>&1)"
  grep -E 'PD_RESULT|Expected|Actual' <<<"$out"
  if ! grep -q 'PD_RESULT.*converged=true clean=true' <<<"$out"; then
    echo "::error::kill point $k: verify failed"
    rc=1
  fi
done
exit $rc
