#!/usr/bin/env bash
# run_downgrade_harness.sh — the install storage downgrade harness (design
# 10.2 and 10.3). The PUBLISHED flutter_edge_ai 2.8.0 installs one model per
# old role; the train (2.9.0) starts over that state, installs a model of
# every role it has and uninstalls one of the 2.8 models; 2.8.0 runs again
# over what 2.9.0 left (downgrade), installs one of 2.9's models again and
# uninstalls one of its own; the train runs once more (re-upgrade). Each step
# is one "app start" sharing one state directory: the app's file system
# (behind a fake path_provider) and SharedPreferences (saved as JSON).
#
# Native only, on a macOS or Linux host (the VM; no device). Needs network
# the first time (the hosted flutter_edge_ai 2.8.0).
#
# Usage: tool/install_storage_compat/run_downgrade_harness.sh
# Env:   FLUTTER (default: flutter on PATH); PUB_GET_FLAGS (e.g. --offline)
# The published package resolves with --enforce-lockfile.
# Exit:  0 every step green · non-zero on the first failing step.
set -euo pipefail

flutter="${FLUTTER:-flutter}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/install_storage_compat.XXXXXX")"
export INSTALL_COMPAT_STATE="$work/state"
mkdir -p "$INSTALL_COMPAT_STATE"
echo "==> state: $INSTALL_COMPAT_STATE"

step() {
  local dir="$1" file="$2" lock=""
  # The published side runs exactly the committed lock file.
  if [[ "$dir" == published ]]; then lock="--enforce-lockfile"; fi
  echo "==> $(basename "$dir"): $file"
  (cd "$here/$dir" &&
    "$flutter" pub get ${PUB_GET_FLAGS:-} $lock >/dev/null &&
    "$flutter" test "$file")
}

step published test/step1_install_old_roles_test.dart
step train test/step2_upgrade_test.dart
step published test/step3_downgrade_test.dart
step train test/step4_reupgrade_test.dart

echo "==> downgrade harness green (state kept in $work)"
