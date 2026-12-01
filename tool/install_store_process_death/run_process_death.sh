#!/usr/bin/env bash
# Usage: tool/install_store_process_death/run_process_death.sh <device id> <scenario> <kill point>...
#   scenario: migration (the kill falls in the first-start migration, which
#   writes 6 keys here) or hook (after the migration, between an install's
#   record write and its manifest write; kill point 1).
# For each kill point: phase kill (the app SIGKILLs itself before that store
# write), then phase verify (prints PD_RESULT), then phase cleanup, which
# removes the files the app wrote. Phase kill always "fails": its process
# dies; only phase verify's result counts. The app stays installed between
# phases (--no-uninstall): its data is what is tested.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
device="$1"; scenario="$2"; shift 2
flutter pub get >/dev/null
run() { flutter test integration_test/process_death_test.dart -d "$device" --no-uninstall "$@" 2>&1; }
rc=0
for k in "$@"; do
  echo "==> $scenario, kill point $k on $device"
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
  # C2 (what survived is exactly what was acknowledged) holds on Android,
  # and the test asserts it there: both the line and the test's pass count.
  if ! grep -q 'PD_RESULT.*c2=true converged=true clean=true' <<<"$out" ||
     ! grep -q 'All tests passed' <<<"$out"; then
    echo "::error::kill point $k: verify failed"; rc=1
  fi
  root="$(sed -n 's/^.*PD_ROOT //p' <<<"$out" | head -1)"
  if [[ "$root" != */no_backup/flutter_edge_ai ]]; then
    echo "::error::the v2 root '$root' is not no_backup/flutter_edge_ai"; rc=1
  fi
  run --dart-define=PD_PHASE=cleanup | grep -E 'PD_RESULT' || true
done
exit $rc
