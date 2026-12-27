#!/usr/bin/env bash
#
# Analyze, test and format-check every codelab step app under codelabs/.
#
# Each step is a standalone app. Pushes and nightly runs resolve the PUBLISHED
# packages, exactly like a learner's checkout. A rename PR can opt into local
# workspace overrides so the packages can be tested before their first publish.
#
# Apps are discovered, not listed, so adding a codelab needs no edit here.
set -euo pipefail

cd "$(dirname "$0")/.."

# The depth is exactly codelabs/<codelab-id>/<step>/pubspec.yaml, so
# -mindepth 3 -maxdepth 3 both skips a pubspec.yaml sitting higher up (there is
# none today, and if one appears it is not a step app) and cannot descend into
# a build/ or .dart_tool/ directory.
# Portable collection: `mapfile` is bash 4+, and macOS still ships bash 3.2,
# so the script would silently do nothing on a maintainer's laptop.
APPS=()
while IFS= read -r line; do
  APPS+=("$line")
done < <(find codelabs -mindepth 3 -maxdepth 3 -name pubspec.yaml \
           -not -path '*/_*' -print | sort)

# Fail closed. A discovery bug that finds nothing must not read as "all green".
if [ "${#APPS[@]}" -eq 0 ]; then
  echo "::error::no codelab apps found under codelabs/ — discovery is broken"
  exit 1
fi

echo "Found ${#APPS[@]} codelab step app(s)."
failed=0

# New package names do not exist on pub.dev until the rename PR merges and its
# release is published. PR CI therefore writes temporary overrides for the
# packages in this checkout. Push/nightly CI deliberately leaves this disabled
# so it continues to catch regressions in the versions learners actually get.
LOCAL_OVERRIDE_FILES=()
cleanup_local_overrides() {
  if [ "${#LOCAL_OVERRIDE_FILES[@]}" -gt 0 ]; then
    rm -f -- "${LOCAL_OVERRIDE_FILES[@]}"
  fi
}
trap cleanup_local_overrides EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "${CODELAB_USE_LOCAL_PACKAGES:-0}" = "1" ]; then
  WORKSPACE_PUBSPECS=()
  while IFS= read -r line; do
    WORKSPACE_PUBSPECS+=("$line")
  done < <(find packages -mindepth 2 -maxdepth 2 -name pubspec.yaml -print | sort)
  if [ "${#WORKSPACE_PUBSPECS[@]}" -eq 0 ]; then
    echo "::error::no packages found under packages/ — discovery is broken"
    exit 1
  fi
  for pubspec in "${APPS[@]}"; do
    app="$(dirname "$pubspec")"
    override="$app/pubspec_overrides.yaml"
    if [ -e "$override" ] || [ -L "$override" ]; then
      echo "::error::$override already exists — refusing to overwrite it"
      exit 1
    fi
    LOCAL_OVERRIDE_FILES+=("$override")
    # Every package of the workspace, read from packages/*/pubspec.yaml, so
    # a new package (litertlm_dart, which speech and litertlm depend on) is
    # overridden without an edit here. An override of a package an app does
    # not use changes nothing.
    {
      echo "dependency_overrides:"
      for package_pubspec in "${WORKSPACE_PUBSPECS[@]}"; do
        dir="$(dirname "$package_pubspec")"
        name="$(sed -n 's/^name:[[:space:]]*\([A-Za-z0-9_]*\).*/\1/p' "$package_pubspec" | head -n 1)"
        if [ -z "$name" ]; then
          echo "::error::$package_pubspec has no name" >&2
          exit 1
        fi
        echo "  $name:"
        echo "    path: ../../../$dir"
      done
    } > "$override"
  done
fi

for pubspec in "${APPS[@]}"; do
  app="$(dirname "$pubspec")"
  echo ""
  echo "=== $app ==="
  (
    cd "$app" || exit 1
    # `flutter analyze` covers integration_test/ where it exists, so the format
    # check has to as well — otherwise drift there passes CI. Not `dart format .`,
    # which would also walk build/ on a maintainer's machine.
    fmt_dirs=(lib test)
    if [ -d integration_test ]; then fmt_dirs+=(integration_test); fi

    # One `&&` chain, deliberately: `set -e` does NOT apply inside a compound
    # command on the left of `||`, so with plain newlines this subshell's exit
    # status was whatever the LAST command returned. `flutter analyze` and the
    # format check failed silently for every app until this was chained.
    # integration_test/ suites need a device and a multi-hundred-MB model
    # download; they are deliberately not RUN here.
    flutter pub get &&
    flutter analyze &&
    dart format --output=none --set-exit-if-changed "${fmt_dirs[@]}" &&
    flutter test
  ) || { echo "::error::$app failed"; failed=1; }
done

# One real compile, per codelab. `flutter analyze` type-checks Dart and stops
# there; it never opens web/index.html, never runs the web compiler, and would
# not notice a step app whose platform directories are missing or malformed.
# Web is the one target a Linux CI runner can build for all six-platform apps —
# Android needs an SDK, Apple targets need a Mac, Windows needs Windows — so it
# is the only build this gate can honestly claim. One `complete/` per codelab is
# built and no other step: a `complete/` is a superset of its own steps, and a
# build is ~20 s each.
built=0
for app in codelabs/*/complete; do
  echo ""
  echo "=== $app: flutter build web --release ==="
  ( cd "$app" && flutter build web --release ) \
    || { echo "::error::$app failed to build for web"; failed=1; }
  built=$((built + 1))
done

# Fail closed, the way discovery does above. Every codelab has a `complete/` —
# it is the finished app both texts point the learner at — so the number of
# builds has to equal the number of codelabs. Rename or drop one and the glob
# quietly skips it: a build that never ran must not read as one that passed.
codelab_count="$(printf '%s\n' "${APPS[@]}" | cut -d/ -f2 | sort -u | wc -l | tr -d ' ')"
if [ "$built" -ne "$codelab_count" ]; then
  echo "::error::built $built web app(s) for $codelab_count codelab(s) — a complete/ directory is missing or renamed"
  failed=1
fi

# Cross-codelab invariants, declared rather than hand-checked: a later codelab's
# starter IS an earlier codelab's finished app, and both texts tell the learner
# so. Without this the property drifts the first time someone edits one side.
#
# One source can feed several starters — Getting Started's finished app is where
# every codelab that continues it begins — so this is a list of pairs, not a
# map, and a new row is all a new continuation needs.
#
# It is a list of the codelabs that DO continue another, not of all of them. A
# starter is free to be its own app: function-calling's is Step 2 without the
# tools, on the 284 MB model that codelab is actually about, because inheriting
# Getting Started's finished app meant downloading a licence-gated half-gigabyte
# model that the next step then replaced and never opened again. Multimodal's is
# Step 2 without the vision flag, for the same reason — and SHARED_STEPS below
# holds it to that.
MIRRORS=(
  "codelabs/getting-started-flutter-gemma/complete|codelabs/inference-engines-flutter-gemma/step_01_starter"
  "codelabs/getting-started-flutter-gemma/complete|codelabs/on-device-rag-flutter-gemma/step_01_starter"
  "codelabs/getting-started-flutter-gemma/complete|codelabs/voice-assistant-flutter-gemma/step_01_starter"
)

# Fail closed, the way discovery does above. An emptied or mistyped table must
# not read as "every mirror holds"; there is at least one real pair today.
if [ "${#MIRRORS[@]}" -eq 0 ]; then
  echo "::error::MIRRORS is empty — the cross-codelab check cannot run"
  exit 1
fi

for pair in "${MIRRORS[@]}"; do
  src="${pair%%|*}"
  dst="${pair##*|}"
  echo ""
  echo "=== $dst must equal $src (lib, test) ==="
  for sub in lib test; do
    # Fail closed: a renamed directory must not read as "nothing to compare".
    if [ ! -d "$src/$sub" ] || [ ! -d "$dst/$sub" ]; then
      echo "::error::$src/$sub or $dst/$sub is missing — the mirror check cannot run"
      failed=1
      continue
    fi
    diff -r "$src/$sub" "$dst/$sub" \
      || { echo "::error::$dst/$sub has drifted from $src/$sub"; failed=1; }
  done
done

# Consecutive steps INSIDE one codelab, where the whole lesson is that almost
# nothing changed. MIRRORS cannot express this: it compares a lib/ directory
# whole, and here exactly one file has to differ — it is the step.
#
# Multimodal's Step 2 text tells the learner to diff the two apps and says
# which files come back identical. That sentence is the evidence for the
# codelab's central claim — a modality is a session flag, not a second model —
# so it has to be enforced rather than believed. Add a comment to
# step_01_starter/lib/main.dart, forget step_02_vision, and without this the
# text goes quietly false while every other check stays green.
#
# `<src>|<dst>|<same...>|<differs>`: the files that must match, then the one
# that must NOT. Both halves are asserted. Guarding only the first would let a
# step that teaches nothing pass — if chat_page.dart ever matched too, Step 2
# would have no diff at all, and that is just as wrong as drift.
SHARED_STEPS=(
  "codelabs/multimodal-flutter-gemma/step_01_starter|codelabs/multimodal-flutter-gemma/step_02_vision|lib/model.dart lib/main.dart lib/download_page.dart|lib/chat_page.dart"
)

# Fail closed, as above: an emptied table must not read as "every step holds".
if [ "${#SHARED_STEPS[@]}" -eq 0 ]; then
  echo "::error::SHARED_STEPS is empty — the within-codelab check cannot run"
  exit 1
fi

for row in "${SHARED_STEPS[@]}"; do
  IFS='|' read -r src dst same differs <<< "$row"
  echo ""
  echo "=== $dst shares all but $differs with $src ==="

  # Fail closed on a half-emptied row, the way the table itself does above. An
  # empty file list runs the loop below zero times and reports nothing, and an
  # empty last field leaves the other half of the invariant unasserted — both
  # read as "checked and fine" without a single comparison having happened.
  if [ -z "$same" ] || [ -z "$differs" ]; then
    echo "::error::the SHARED_STEPS row for $dst is missing a file list — the check cannot run"
    failed=1
    continue
  fi

  for f in $same; do
    # Fail closed: a renamed file must not read as "nothing to compare".
    if [ ! -f "$src/$f" ] || [ ! -f "$dst/$f" ]; then
      echo "::error::$src/$f or $dst/$f is missing — the shared-file check cannot run"
      failed=1
      continue
    fi
    # Every non-zero status fails here — 1 (they differ) and 2 (could not be
    # compared) alike — which is what makes this half safe by construction.
    diff "$src/$f" "$dst/$f" \
      || { echo "::error::$dst/$f has drifted from $src/$f — the text says these are identical"; failed=1; }
  done

  if [ ! -f "$src/$differs" ] || [ ! -f "$dst/$differs" ]; then
    echo "::error::$src/$differs or $dst/$differs is missing — the shared-file check cannot run"
    failed=1
  else
    # The other half cannot be written the same way, because here a difference
    # is the PASS. `diff` exits 0 identical, 1 different, and >1 when it could
    # not compare at all — and `elif diff -q …; then` reads every non-zero
    # alike, so an unreadable file (2) would take the "they differ" branch and
    # this invariant would pass without having been checked. Status 1 has to be
    # named. `|| status=$?` and not a bare call: under `set -e` an untested
    # non-zero would abort the script before the case could run.
    status=0
    diff -q "$src/$differs" "$dst/$differs" >/dev/null || status=$?
    case "$status" in
      0) echo "::error::$dst/$differs is identical to $src/$differs — this step teaches nothing"; failed=1 ;;
      1) ;;
      *) echo "::error::diff could not compare $src/$differs with $dst/$differs (status $status)"; failed=1 ;;
    esac
  fi
done

# Web model storage, engine bootstrap and the embeddings loader — delegated to
# tool/check_codelab_web_storage.py, which needs a parser rather than a grep
# (a commented-out <script> loads nothing, and a TODO mentioning
# `FlutterEdgeAi.initialize(` is not a call). It runs after the loop above so
# every app's .dart_tool/package_config.json exists: the JS is compared against
# the package each app RESOLVES, not this repo's unreleased copy.
echo ""
echo "=== web model storage ==="
# The guard's own tests first: they are seconds, they need no flutter, and a
# guard nobody proves still fires is worth less than no guard at all.
python3 tool/check_codelab_web_storage_test.py || failed=1
python3 tool/check_codelab_web_storage.py "$PWD" || failed=1

# The release skill's LiteTune version check (step 12e) reads PyPI, so only its
# own tests run here: offline, and a release-time guard should still be proven.
echo ""
echo "=== LiteTune version check (tests) ==="
python3 tool/check_litetune_docs_test.py || failed=1

# One identity per codelab, and the two halves pull in opposite directions, so
# both are asserted:
#
#   1. Every app INSIDE a codelab declares the SAME id. That is what lets Step 3
#      open the model Step 2 downloaded — a promise every codelab text makes.
#   2. No two codelabs share one. Three of them once shipped as
#      dev.fluttergemma.gemma_quickstart: one Android install and one macOS
#      container between them, so the multimodal app opened with Getting
#      Started's model already "installed" — a model it never downloaded and
#      could not use.
#
# Per platform, because each keys its own container and one codelab is
# deliberately on a different prefix on Apple than it is on Linux. A platform
# that carries no id (a Windows app stores under %LOCALAPPDATA%, which is
# app-independent) is not listed here.
id_for() {
  local app="$1" file=""
  case "$2" in
    android) file="$app/android/app/build.gradle.kts" ;;
    ios)     file="$app/ios/Runner.xcodeproj/project.pbxproj" ;;
    macos)   file="$app/macos/Runner/Configs/AppInfo.xcconfig" ;;
    linux)   file="$app/linux/CMakeLists.txt" ;;
  esac
  [ -f "$file" ] || return 0
  # `|| true` on each: `set -o pipefail` above turns both "grep matched
  # nothing" and `head`'s SIGPIPE into a script-killing failure, and an id this
  # cannot read must reach the empty-string guard below rather than abort here.
  case "$2" in
    android) sed -n 's/.*applicationId *= *"\([^"]*\)".*/\1/p' "$file" | head -1 || true ;;
    # The test target's id is the app's plus `.RunnerTests`, so it is dropped
    # rather than counted as a second, colliding identity.
    ios)     { sed -n 's/.*PRODUCT_BUNDLE_IDENTIFIER = \([^;]*\);.*/\1/p' "$file" \
               | grep -v '\.RunnerTests$' | sort -u | head -1; } || true ;;
    macos)   sed -n 's/^PRODUCT_BUNDLE_IDENTIFIER *= *\(.*[^ ]\) *$/\1/p' "$file" | head -1 || true ;;
    linux)   sed -n 's/.*set(APPLICATION_ID *"\([^"]*\)").*/\1/p' "$file" | head -1 || true ;;
  esac
}

for platform in android ios macos linux; do
  echo ""
  echo "=== $platform application id: one per codelab, and no two alike ==="
  pairs=""
  for pubspec in "${APPS[@]}"; do
    app="$(dirname "$pubspec")"
    codelab="$(echo "$app" | cut -d/ -f2)"
    id="$(id_for "$app" "$platform")"
    # Fail closed, the way discovery does above. A moved, renamed or reformatted
    # declaration must not read as "no collision found".
    if [ -z "$id" ]; then
      echo "::error::$app declares no $platform application id — the identity check cannot run"
      failed=1
      continue
    fi
    pairs="$pairs$codelab $id
"
  done

  # Property 1: a codelab whose steps disagree appears twice after `sort -u`.
  split="$(printf '%s' "$pairs" | sort -u | cut -d' ' -f1 | uniq -d)"
  if [ -n "$split" ]; then
    for codelab in $split; do
      echo "::error::$codelab does not share one $platform id across its steps:"
      printf '%s' "$pairs" | sort -u | grep "^$codelab " | sed 's/^/    /'
    done
    failed=1
  fi

  # Property 2: an id claimed by two codelabs appears twice with the codelab
  # column dropped.
  shared="$(printf '%s' "$pairs" | sort -u | awk '{print $2}' | sort | uniq -d)"
  if [ -n "$shared" ]; then
    for id in $shared; do
      echo "::error::$platform id $id is claimed by more than one codelab:"
      printf '%s' "$pairs" | sort -u | grep " $id\$" | sed 's/^/    /'
    done
    failed=1
  fi

  printf '%s' "$pairs" | sort -u | sed 's/^/  /'
done

exit "$failed"
