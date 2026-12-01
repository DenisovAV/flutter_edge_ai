#!/usr/bin/env bash
# run_downgrade_harness.sh — install storage v2 (design 18.2, PR 1): the
# downgrade harness for the four old roles. The train (this checkout, 2.9.0)
# installs a model of each role; the PUBLISHED flutter_edge_ai 2.8.0 then runs
# over the same SharedPreferences file and directories, must list, install-
# check and restore every one of them, uninstall one and clean up as always,
# delete nothing under the v2 root and leave every fea_v2_ key byte for byte;
# then the train reopens the state and reconciliation drops only the model
# 2.8.0 uninstalled.
#
# Needs network the first time (hosted flutter_edge_ai 2.8.0). macOS or Linux
# host.
#
# Usage: tool/install_store_compat/run_downgrade_harness.sh
# Exit:  0 every step green · non-zero on the first failing step.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for side in train published; do
  if [[ "$(tail -n +2 "$here/$side/test/support.dart")" != "$(cat "$here/support_common.dart")" ]]; then
    echo "::error::$side/test/support.dart differs from support_common.dart" >&2
    exit 1
  fi
done

work="$(mktemp -d "${TMPDIR:-/tmp}/install_store_compat.XXXXXX")"
export INSTALL_COMPAT_DIR="$work"
echo "==> app state: $INSTALL_COMPAT_DIR"

step() {
  local dir="$1" file="$2"
  echo "==> $dir: $file"
  (cd "$here/$dir" && flutter pub get >/dev/null && flutter test "$file")
}

step train test/write_29_state_test.dart
step published test/downgrade_28_test.dart
step train test/verify_29_state_test.dart

echo "==> downgrade harness green (state kept in $work)"
