#!/usr/bin/env bash
# Install storage v2 across a real death of the app process, on one device.
#
# For each kill point, kill method, variant and round: set the phase on the
# host server (tool/process_death/serve.py), run the example's
# integration_test/install_process_death_test.dart (phase write), wait for
# its `FEA_KILL_READY <point>` line, kill the app the platform's way, run the
# same test again (phase verify: the same dart-defines, so the same binary)
# and read its `FEA_VERIFY PASS|FAIL` line. Exits non-zero when any run
# failed.
#
# Usage:
#   tool/process_death/run.sh -d <device id> [--points a,b] [--rounds N]
#       [--kills am,kill9] [--variants finished,running] [--port 18765]
#       [--model-base URL] [--adhoc-sign]
#
#   -d            flutter device id: `macos`, an Android serial
#                 (emulator-5554) or an iOS device's UDID
#   --points      default: every point the test knows
#   --rounds      rounds per combination (default 3)
#   --kills       Android only: `am` (HOME, then `am kill <package>`) and
#                 `kill9` (`kill -9 <pid>` as the app's user); default both.
#                 Never force-stop: it also cancels the app's WorkManager
#                 work, which the download replay (#873) is about.
#   --variants    the download point's: `finished` (the host lets the held
#                 downloads finish while the app is dead, then verifies),
#                 `running` (the downloads still run when verify starts,
#                 which lets them finish after core's start), `dead` (the
#                 host ends them for good: held ones close, new requests of
#                 their files answer 404 until verify releases them). Default: Android finished,running; iOS
#                 running; macOS dead (desktop downloads die with the app)
#   --model-base  the URL the app reaches the server at. Default
#                 http://127.0.0.1:<port> (Android through `adb reverse`);
#                 on iOS the Mac's LAN address
#   --ios-bundle-id  the app iOS kills (default: the example's Debug id)
#   --adhoc-sign  macOS only: sign the example ad hoc for the runs (backs up
#                 macos/Runner.xcodeproj/project.pbxproj, restores it on exit
#                 and checks the restore with cmp)
#
# Environment: FLUTTER (default: flutter on PATH), ADB (default: adb),
# PD_FLUTTER_VERBOSE=1 (`flutter test -v`, to see what the tool sends the
# device),
# PD_READY_TIMEOUT / PD_VERIFY_TIMEOUT (seconds per phase, build included;
# default 1800).
#
# AGENTS.md Rule 6: native targets run `flutter test`, never `flutter drive`.
# A DDP phone cannot attach `flutter test`; this is for a local emulator, a
# cabled phone, an iPhone or this Mac.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
EXAMPLE="$REPO/packages/flutter_edge_ai/example"
TEST=integration_test/install_process_death_test.dart
FLUTTER="${FLUTTER:-flutter}"
ADB="${ADB:-adb}"
ANDROID_PACKAGE=dev.flutterberlin.flutter_gemma_example
# The exact binary `flutter test -d macos` runs: never another copy of it.
MACOS_APP_PATH="$EXAMPLE/build/macos/Build/Products/Debug/flutter_edge_ai_example.app/Contents/MacOS/flutter_edge_ai_example"
# The example's Debug bundle id (ios/Runner.xcodeproj).
IOS_BUNDLE_ID=dev.flutterberlin.flutterGemmaExample5

DEVICE=""
POINTS="download,after_publish,before_manifest,during_takeover,takeover_before_forget,during_activation,during_removal"
ROUNDS=3
KILLS=""
VARIANTS=""
PORT=18765
MODEL_BASE=""
ADHOC_SIGN=0
# Seconds; each phase includes its build (a loaded machine has taken 740 s).
READY_TIMEOUT="${PD_READY_TIMEOUT:-1800}"
VERIFY_TIMEOUT="${PD_VERIFY_TIMEOUT:-1800}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d) DEVICE="$2"; shift 2 ;;
    --points) POINTS="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --kills) KILLS="$2"; shift 2 ;;
    --variants) VARIANTS="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --model-base) MODEL_BASE="$2"; shift 2 ;;
    --adhoc-sign) ADHOC_SIGN=1; shift ;;
    --ios-bundle-id) IOS_BUNDLE_ID="$2"; shift 2 ;;
    -h|--help) sed -n '2,42p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$DEVICE" ]] || { echo "-d <device id> is required" >&2; exit 2; }

if [[ "$DEVICE" == macos ]]; then
  PLATFORM=macos
elif "$ADB" devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1}' |
    grep -qx "$DEVICE"; then
  PLATFORM=android
else
  PLATFORM=ios
fi
if [[ -z "$KILLS" ]]; then
  [[ "$PLATFORM" == android ]] && KILLS="am,kill9" || KILLS="default"
fi
if [[ -z "$VARIANTS" ]]; then
  case "$PLATFORM" in
    android) VARIANTS="finished,running" ;;
    ios) VARIANTS="running" ;;
    macos) VARIANTS="dead" ;;
  esac
fi

LOGS="$(mktemp -d "${TMPDIR:-/tmp}/process_death.XXXXXX")"
echo "platform=$PLATFORM device=$DEVICE logs=$LOGS"

SERVER_PID=""
FLUTTER_PID=""
PBXPROJ="$EXAMPLE/macos/Runner.xcodeproj/project.pbxproj"
PBXPROJ_BACKUP="$LOGS/project.pbxproj.orig"
# A build may rewrite the Podfile locks: each is put back as it was at start,
# whatever it held (a change of someone else's included).
PODFILE_LOCKS=("$EXAMPLE/ios/Podfile.lock" "$EXAMPLE/macos/Podfile.lock")
for lock in "${PODFILE_LOCKS[@]}"; do
  [[ -f "$lock" ]] && cp "$lock" "$LOGS/$(basename "$(dirname "$lock")").Podfile.lock.orig"
done

cleanup() {
  [[ -n "$FLUTTER_PID" ]] && kill "$FLUTTER_PID" 2>/dev/null
  [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null
  if [[ "$PLATFORM" == android ]]; then
    "$ADB" -s "$DEVICE" reverse --remove "tcp:$PORT" >/dev/null 2>&1
  fi
  if [[ -f "$PBXPROJ_BACKUP" ]]; then
    cp "$PBXPROJ_BACKUP" "$PBXPROJ"
    if cmp -s "$PBXPROJ_BACKUP" "$PBXPROJ"; then
      echo "project.pbxproj restored"
    else
      echo "project.pbxproj NOT restored: compare with $PBXPROJ_BACKUP" >&2
    fi
  fi
  local lock backup
  for lock in "${PODFILE_LOCKS[@]}"; do
    backup="$LOGS/$(basename "$(dirname "$lock")").Podfile.lock.orig"
    if [[ -f "$backup" ]] && ! cmp -s "$backup" "$lock"; then
      cp "$backup" "$lock"
      echo "$lock put back as it was at start"
    fi
  done
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if [[ "$ADHOC_SIGN" == 1 ]]; then
  [[ "$PLATFORM" == macos ]] || { echo "--adhoc-sign is macOS only" >&2; exit 2; }
  cp "$PBXPROJ" "$PBXPROJ_BACKUP"
  sed -i '' \
    -e 's/CODE_SIGN_IDENTITY = "Apple Development"/CODE_SIGN_IDENTITY = "-"/' \
    -e 's/DEVELOPMENT_TEAM = 2U7DD3DNRL/DEVELOPMENT_TEAM = ""/' \
    -e 's/CODE_SIGN_STYLE = Automatic/CODE_SIGN_STYLE = Manual/' \
    "$PBXPROJ"
fi

# The server listens only where the device reaches it: loopback for this
# Mac and for Android (`adb reverse`), the address of MODEL_BASE otherwise.
if [[ -z "$MODEL_BASE" ]]; then
  if [[ "$PLATFORM" == ios ]]; then
    MODEL_BASE="http://$(ipconfig getifaddr en0 || ipconfig getifaddr en1):$PORT"
  else
    MODEL_BASE="http://127.0.0.1:$PORT"
  fi
fi
HOST="$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.urlparse(sys.argv[1]).hostname)' "$MODEL_BASE")"
[[ "$PLATFORM" == android ]] && HOST=127.0.0.1

python3 -I "$REPO/tool/process_death/serve.py" --host "$HOST" --port "$PORT" \
  >"$LOGS/server.log" 2>&1 &
SERVER_PID=$!
server() { curl -sf "http://$HOST:$PORT$1"; }
for _ in $(seq 1 50); do server /__stalled >/dev/null && break; sleep 0.2; done
server /__stalled >/dev/null ||
  { echo "the server did not start: $LOGS/server.log" >&2; exit 1; }
if [[ "$PLATFORM" == android ]]; then
  "$ADB" -s "$DEVICE" reverse "tcp:$PORT" "tcp:$PORT" >/dev/null ||
    { echo "adb reverse failed" >&2; exit 1; }
fi
echo "server pid=$SERVER_PID model base=$MODEL_BASE"

android_pid() {
  "$ADB" -s "$DEVICE" shell pidof "$ANDROID_PACKAGE" 2>/dev/null | tr -d '\r'
}

kill_app() { # kill method
  case "$PLATFORM" in
    macos)
      local pids
      pids="$(pgrep -f "^$MACOS_APP_PATH")"
      [[ -n "$pids" ]] || { echo "   no app process to kill" >&2; return 1; }
      kill -9 $pids
      sleep 1
      ! pgrep -f "^$MACOS_APP_PATH" >/dev/null ||
        { echo "   the app is still running" >&2; return 1; }
      ;;
    android)
      local pid
      pid="$(android_pid)"
      [[ -n "$pid" ]] || { echo "   no app process to kill" >&2; return 1; }
      case "$1" in
        am)
          # `am kill` kills only a process in the background, safe to kill.
          "$ADB" -s "$DEVICE" shell input keyevent KEYCODE_HOME
          for _ in $(seq 1 30); do
            sleep 1
            "$ADB" -s "$DEVICE" shell am kill "$ANDROID_PACKAGE"
            [[ " $(android_pid) " == *" $pid "* ]] || break
          done
          ;;
        kill9)
          "$ADB" -s "$DEVICE" shell run-as "$ANDROID_PACKAGE" kill -9 "$pid"
          sleep 1
          ;;
      esac
      if [[ " $(android_pid) " == *" $pid "* ]]; then
        if [[ "$1" == am ]]; then
          # Not safe to kill for Android (a WorkManager job runs in it, as
          # at the download point): `am kill` cannot reach this state.
          echo "   SKIP: am kill refused process $pid (not safe to kill)" >&2
          return 2
        fi
        echo "   process $pid is still running after $1" >&2
        return 1
      fi
      local again
      again="$(android_pid)"
      [[ -z "$again" ]] ||
        echo "   the app's process came back headless: $again (WorkManager)"
      ;;
    ios)
      local pid
      # The app's install location by its bundle id, then its process.
      xcrun devicectl device info apps --device "$DEVICE" \
        --bundle-id "$IOS_BUNDLE_ID" --json-output "$LOGS/apps.json" \
        >/dev/null 2>&1
      xcrun devicectl device info processes --device "$DEVICE" \
        --json-output "$LOGS/processes.json" >/dev/null 2>&1
      pid="$(python3 -I -c '
import json, sys
apps = json.load(open(sys.argv[1]))["result"]["apps"]
if apps:
    url = apps[0]["url"].rstrip("/") + "/"
    for p in json.load(open(sys.argv[2]))["result"]["runningProcesses"]:
        if p.get("executable", "").startswith(url):
            print(p["processIdentifier"]); break
' "$LOGS/apps.json" "$LOGS/processes.json" 2>/dev/null)"
      [[ -n "$pid" ]] || { echo "   no app process to kill" >&2; return 1; }
      xcrun devicectl device process terminate --device "$DEVICE" \
        --pid "$pid" --kill >/dev/null
      ;;
  esac
}

flutter_test() { # log
  local verbose=()
  [[ "${PD_FLUTTER_VERBOSE:-}" == 1 ]] && verbose=(-v)
  (cd "$EXAMPLE" && exec "$FLUTTER" test ${verbose[@]+"${verbose[@]}"} "$TEST" -d "$DEVICE" \
    --no-uninstall --dart-define=MODEL_BASE="$MODEL_BASE") >"$1" 2>&1
}

descendants() { # pid
  local child
  for child in $(pgrep -P "$1"); do
    echo "$child"
    descendants "$child"
  done
}

# SIGKILL the flutter tool and everything it started, at once: no shutdown
# hook of the tool runs. Before the app is killed: when the test device dies,
# the tool's finalizer stops the app (on Android `am force-stop`, which
# cancels the app's WorkManager work, the download replay of #873).
kill_flutter_now() {
  [[ -n "$FLUTTER_PID" ]] || return 0
  kill -9 "$FLUTTER_PID" $(descendants "$FLUTTER_PID") 2>/dev/null
  wait "$FLUTTER_PID" 2>/dev/null
  FLUTTER_PID=""
}

stop_flutter() {
  [[ -n "$FLUTTER_PID" ]] || return 0
  # A flutter tool stalled after its build can outlive SIGTERM, then
  # install and run the app later, under the next round's control: SIGKILL
  # it, and the processes it started, after a grace period.
  local children
  children="$(descendants "$FLUTTER_PID")"
  kill "$FLUTTER_PID" 2>/dev/null
  for _ in $(seq 1 20); do
    kill -0 "$FLUTTER_PID" 2>/dev/null || break
    sleep 0.5
  done
  kill -9 "$FLUTTER_PID" $children 2>/dev/null
  wait "$FLUTTER_PID" 2>/dev/null
  FLUTTER_PID=""
}

RESULTS=()
FAILED=0

run_one() { # point kill variant round
  local point="$1" kill="$2" variant="$3" round="$4"
  local tag="$point.$kill.$variant.$round"
  local wlog="$LOGS/$tag.write.log" vlog="$LOGS/$tag.verify.log"
  echo "== $point kill=$kill variant=$variant round $round: write"
  server /__hold >/dev/null
  server "/__control?phase=write&point=$point&variant=$variant" >/dev/null
  flutter_test "$wlog" &
  FLUTTER_PID=$!
  local start=$SECONDS
  while ! grep -q "FEA_KILL_READY $point" "$wlog" 2>/dev/null; do
    if ! kill -0 "$FLUTTER_PID" 2>/dev/null; then
      echo "   write ended before FEA_KILL_READY (see $wlog)"
      grep -E "FEA_|Error|Exception|failed" "$wlog" | tail -20
      FLUTTER_PID=""
      return 1
    fi
    if ((SECONDS - start >= READY_TIMEOUT)); then
      echo "   no FEA_KILL_READY after ${READY_TIMEOUT}s (see $wlog)"
      stop_flutter
      return 1
    fi
    sleep 0.2
  done
  grep -E "FEA_(PARKED|BACKUP_FLAG|CONTAINER|SENTINEL)" "$wlog" | sed 's/^[^F]*FEA_/   FEA_/'
  echo "   ready; killing the app ($kill)"
  local requested_at_kill
  requested_at_kill="$(server /__requested)"
  kill_flutter_now
  kill_app "$kill"
  local killed=$?
  if ((killed != 0)); then
    stop_flutter
    # The app stays alive: end it before the next round.
    [[ "$PLATFORM" == android ]] &&
      "$ADB" -s "$DEVICE" shell run-as "$ANDROID_PACKAGE" kill -9 \
        $(android_pid) 2>/dev/null
    server /__reset >/dev/null
    return "$killed"
  fi
  stop_flutter

  if [[ "$point" == download ]]; then
    case "$variant" in
      # The transfers the kill left end for good: held ones close short,
      # and every new request of a held name (the downloader's own restart,
      # #873) answers 404, a final failure, until verify releases them.
      dead) server /__refuse >/dev/null ;;
      finished)
        # The downloads the kill left may finish while the app is dead: the
        # downloader's own process work (WorkManager) asks again. Released,
        # then up to 180 s for a new request of a held name, then for it to
        # end.
        local before="$requested_at_kill" after waited=0
        server /__release >/dev/null
        while ((waited < 180)); do
          after="$(server /__requested)"
          [[ "$after" != "$before" ]] && break
          sleep 2
          waited=$((waited + 2))
        done
        if [[ "$after" != "$before" ]]; then
          for _ in $(seq 1 60); do
            [[ "$(server /__stalled)" == "[]" ]] && break
            sleep 1
          done
          echo "   the downloader asked again after the kill: $after"
        else
          echo "   FAIL: the downloader did not ask again within 180 s of" \
            "the kill (nothing finished while the app was dead)"
          return 1
        fi
        ;;
      running) ;; # held until verify releases it after core's start
    esac
  else
    server /__reset >/dev/null
  fi

  echo "== $point kill=$kill variant=$variant round $round: verify"
  server "/__control?phase=verify&point=$point&variant=$variant" >/dev/null
  flutter_test "$vlog" &
  FLUTTER_PID=$!
  start=$SECONDS
  while kill -0 "$FLUTTER_PID" 2>/dev/null; do
    if ((SECONDS - start >= VERIFY_TIMEOUT)); then
      echo "   verify timed out (see $vlog)"
      stop_flutter
      return 1
    fi
    sleep 1
  done
  wait "$FLUTTER_PID"
  local code=$?
  FLUTTER_PID=""
  server /__reset >/dev/null
  grep -E "FEA_(STATE|CHECK|BACKUP_FLAG)" "$vlog" | sed 's/^[^F]*FEA_/   FEA_/'
  if [[ $code -eq 0 ]] && grep -q "FEA_VERIFY PASS $point" "$vlog"; then
    return 0
  fi
  echo "   verify failed (exit $code, see $vlog)"
  return 1
}

IFS=',' read -r -a POINT_LIST <<<"$POINTS"
IFS=',' read -r -a KILL_LIST <<<"$KILLS"
for point in "${POINT_LIST[@]}"; do
  if [[ "$point" == download ]]; then
    IFS=',' read -r -a VARIANT_LIST <<<"$VARIANTS"
  else
    VARIANT_LIST=(none)
  fi
  for kill in "${KILL_LIST[@]}"; do
    for variant in "${VARIANT_LIST[@]}"; do
      for round in $(seq 1 "$ROUNDS"); do
        run_one "$point" "$kill" "$variant" "$round"
        case $? in
          0) RESULTS+=("$point kill=$kill variant=$variant round $round: PASS") ;;
          2) RESULTS+=("$point kill=$kill variant=$variant round $round: SKIP (the kill cannot reach this state)") ;;
          *) RESULTS+=("$point kill=$kill variant=$variant round $round: FAIL")
             FAILED=1 ;;
        esac
      done
    done
  done
done

echo
echo "== results ($PLATFORM $DEVICE)"
printf '%s\n' "${RESULTS[@]}"
echo "logs: $LOGS"
exit "$FAILED"
