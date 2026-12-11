#!/usr/bin/env bash
# Builds ORT-GenAI v0.20.0 for Android arm64 WITHOUT telemetry and WITH
# guidance (llguidance, for response formats, #859), and packs it the way
# hook/build.dart fetches it: onnxruntime-genai-android-0.20.0-b.zip with
# jni/arm64-v8a/libonnxruntime-genai.so.
#
# Why not Microsoft's AAR: its libonnxruntime-genai.so (0.17.0 to 0.20.0) lists libmat.so
# (the 1DS telemetry SDK) in DT_NEEDED, and libmat.so is 4 KB-aligned, which
# Google Play rejects (API 35+) and a 16 KB-page device cannot load. With
# ENABLE_TELEMETRY=OFF the library needs only liblog/libm/libdl/libc.
#
# Needs: git, Python 3.10+ with `requests` (build.py), cmake with ctest,
# ninja or make, tar, unzip, zip, curl, sha256sum, an Android NDK >= r28
# (16 KB-aligned by default; its llvm-readelf reads the library), and rustup:
# llguidance is Rust, built
# with the pinned toolchain below and its aarch64-linux-android target
# (`rustup toolchain install $RUST_TOOLCHAIN --target aarch64-linux-android`).
#
# Sources: ORT-GenAI and onnxruntime-extensions come from source archives of
# the pinned commits (`git archive`, `gzip -n`, byte-reproducible), checked
# against the SHA-256 below and against the commit `git archive` records in
# them (`git get-tar-commit-id`). Their default URL is this repository's
# `native-onnx-genai-v0.20.0-b` release; GENAI_SRC_URL and EXT_SRC_URL point
# elsewhere. llguidance and corrosion are still fetched by
# the build at the commits ORT-GenAI pins.
# The output is not byte-reproducible across machines: the NDK version and the
# zip entry times change it. The build directory and the Cargo home are
# mapped out of the library's strings (-ffile-prefix-map for C/C++,
# --remap-path-prefix for Rust panic locations), and the build fails when the
# build directory or $HOME is still in it.
#
#   NDK=$HOME/Android/Sdk/ndk/28.2.13676358 \
#   ANDROID_HOME=$HOME/Android/Sdk \
#   packages/flutter_edge_ai_onnx/native/build_genai_android.sh [WORKDIR]
#
# Prints the zip's SHA-256: that is the pin in hook/build.dart.
#
#   NDK=... build_genai_android.sh --check LIB
#
# runs only the checks below on an existing library (NDK names the API 24
# stubs the imports are checked against, and its llvm-readelf). Measured: our
# -b library passes; 0.20.0-a, built without guidance, fails the guidance
# check; Microsoft's 0.17.0 AAR `libonnxruntime-genai.so` fails the
# libmat check (it is 16 KB-aligned, and the alignment check alone fails its
# 4 KB-aligned `libmat.so`); a copy of ours with "OneCollector" appended fails
# the 1DS check; NDK-built libraries fail the others: one also needing
# libandroid.so, one importing getrandom strongly, one importing getentropy
# (API 28). The old `strings | grep -q` form missed Microsoft's library (pipe
# status 141).
#
# Built for API 24, the package's minSdk (0.17.0-a was built for 27).
set -euo pipefail

API=24

# The properties the hook and the review depend on. Each tool's output
# is read whole before it is searched: under pipefail, `tool | grep -q` fails
# with SIGPIPE (141) when grep stops at its first match, and the `if` then
# reads a found string as "not found".
check_lib() {
  local lib=$1 out needed stubs sym undef
  # Guidance is linked: llguidance's tokenizer is in, and ORT-GenAI's refusal
  # for a build without it is not (its n-gram path keeps a different text).
  if ! grep -aqF 'llg_tokenizer' "$lib"; then
    echo "$lib has no llguidance (llg_tokenizer): built without --use_guidance?" >&2; return 1; fi
  if grep -aqF 'Guidance is unavailable in this build' "$lib"; then
    echo "$lib still refuses guidance (built without --use_guidance?)" >&2; return 1; fi
  out=$(readelf -dW "$lib")
  if grep -q 'NEEDED.*libmat' <<<"$out"; then
    echo "$lib still needs libmat.so" >&2; return 1; fi
  # Exactly the four system libraries every Android device has.
  needed=$(sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' <<<"$out" | sort | tr '\n' ' ')
  if [ "$needed" != "libc.so libdl.so liblog.so libm.so " ]; then
    echo "$lib needs $needed, not libc, libdl, liblog and libm" >&2; return 1; fi
  # Every strong import is defined in the API $API stubs. A symbol of a later
  # API may only be imported weak (null on older devices): llguidance's Rust
  # standard library calls getrandom (API 28) only when it resolves.
  out=$(readelf --dyn-syms -W "$lib" | awk '$7 == "UND" && $8 ~ /^getrandom(@|$)/ {print $5}')
  if [ -n "$out" ] && [ "$out" != WEAK ]; then
    echo "$lib imports getrandom ($out), an API 28 symbol, not weak" >&2; return 1; fi
  stubs=$NDK_PREBUILT/sysroot/usr/lib/aarch64-linux-android/$API
  out=$(for s in libc libdl liblog libm; do readelf --dyn-syms -W "$stubs/$s.so"; done |
    awk '$7 != "UND" && $8 != "" {sub(/@.*/, "", $8); print $8}' | sort -u)
  undef=$(readelf --dyn-syms -W "$lib" | awk '$7 == "UND" && $8 != "" && $5 != "WEAK" {sub(/@.*/, "", $8); print $8}' | sort -u)
  sym=$(comm -23 <(echo "$undef") <(echo "$out") | tr '\n' ' ')
  if [ -n "$sym" ]; then
    echo "$lib imports symbols missing from the API $API stubs: $sym" >&2; return 1; fi
  if grep -aqi 'OneCollector' "$lib"; then
    echo "the 1DS endpoint is still in $lib" >&2; return 1; fi
  out=$(readelf -lW "$lib" | awk '/LOAD/ {print $NF}')
  if grep -qv '^0x4000$' <<<"$out"; then
    echo "a PT_LOAD segment of $lib is not 16 KB-aligned" >&2; return 1; fi
}

# The NDK's own host toolchain: its API $API stubs and its llvm-readelf, which
# reads Android libraries on every host (a shell alias would not reach here).
ndk_prebuilt() {
  local hosts
  hosts=$(ls "$NDK/toolchains/llvm/prebuilt")
  if [ "$(wc -l <<<"$hosts")" != 1 ]; then
    echo "$NDK/toolchains/llvm/prebuilt holds more than one host ($(tr '\n' ' ' <<<"$hosts")); use an NDK with one" >&2
    return 1; fi
  NDK_PREBUILT=$NDK/toolchains/llvm/prebuilt/$hosts
}
readelf() { "$NDK_PREBUILT/bin/llvm-readelf" "$@"; }

if [ "${1:-}" = --check ]; then
  : "${NDK:?set NDK: the imports are checked against its API $API stubs}"
  ndk_prebuilt
  check_lib "${2:?--check LIB}" && echo "$2: ok"; exit
fi

GENAI_COMMIT=68745efd083d0cb03b94e7c3f175a918abf428f6  # v0.20.0
EXT_COMMIT=ff54fe1746ae8ce29f5f1ff3fe94cce9d452d88e    # ORT-GenAI's deps.txt pin
MIRROR=https://github.com/DenisovAV/flutter_edge_ai/releases/download/native-onnx-genai-v0.20.0-b
GENAI_SRC_URL=${GENAI_SRC_URL:-$MIRROR/onnxruntime-genai-0.20.0-src.tar.gz}
GENAI_SRC_SHA256=5a163f5deaa662ad8cd594292afc0566803af571fb50115e0d470b1acaad1d89
EXT_SRC_URL=${EXT_SRC_URL:-$MIRROR/onnxruntime-extensions-ff54fe17-src.tar.gz}
EXT_SRC_SHA256=23340172fbe427113ed30e5afad63ba5934b55c495e7f9f18de54473e6319c81
RUST_TOOLCHAIN=1.100.1
ZIP=onnxruntime-genai-android-0.20.0-b.zip
ORT_AAR_URL=https://repo1.maven.org/maven2/com/microsoft/onnxruntime/onnxruntime-android/1.32.0/onnxruntime-android-1.32.0.aar
ORT_AAR_SHA256=8e8dbb412ed4939675a157702f0c1e3621b436a645af7f7244536ac20bfad628

WORK=${1:-$PWD/genai-android-build}
# Compile jobs: one per core can need 1-2 GB each and exhaust a 16 GB machine
# (measured: the OOM killer took the terminal at 12 jobs). JOBS=8 on a bigger one.
JOBS=${JOBS:-4}
: "${NDK:?set NDK to an Android NDK >= r28}"
: "${ANDROID_HOME:?set ANDROID_HOME to the Android SDK}"
ndk_prebuilt
mkdir -p "$WORK" && cd "$WORK"

# fetch_source URL SHA256 COMMIT DIR: a pinned source archive of COMMIT,
# unpacked into DIR. DIR is reused only when its stamp names this archive's
# SHA-256, so neither an interrupted unpack nor an older run's git clone is
# built from.
fetch_source() {
  local url=$1 sha=$2 commit=$3 dir=$4 id
  [ "$(cat "$dir/.source-sha256" 2>/dev/null)" = "$sha" ] && return
  rm -rf "$dir" "$dir.tmp"
  curl -sfL -o "$dir.tar.gz" "$url" || {
    echo "cannot download $url; set the matching *_SRC_URL" >&2; return 1; }
  echo "$sha  $dir.tar.gz" | sha256sum -c -
  id=$(gzip -dc "$dir.tar.gz" | git get-tar-commit-id) || true
  if [ "$id" != "$commit" ]; then
    echo "$dir.tar.gz is an archive of '${id:-no commit}', not $commit" >&2; return 1; fi
  mkdir -p "$dir.tmp" && tar -xzf "$dir.tar.gz" -C "$dir.tmp" --strip-components=1
  echo "$sha" > "$dir.tmp/.source-sha256" && mv "$dir.tmp" "$dir"
}
fetch_source "$GENAI_SRC_URL" "$GENAI_SRC_SHA256" "$GENAI_COMMIT" src
fetch_source "$EXT_SRC_URL" "$EXT_SRC_SHA256" "$EXT_COMMIT" onnxruntime-extensions
# ORT-GenAI builds the extensions its deps.txt names; this is that commit.
deps=$(cat src/cmake/deps.txt)
if ! grep -qF ";$EXT_COMMIT" <<<"$deps"; then
  echo "src/cmake/deps.txt does not pin onnxruntime-extensions $EXT_COMMIT" >&2; exit 1; fi

targets=$(rustup target list --installed --toolchain "$RUST_TOOLCHAIN" 2>/dev/null) || targets=
if ! grep -qx aarch64-linux-android <<<"$targets"; then
  echo "install Rust $RUST_TOOLCHAIN with its Android target: rustup toolchain install $RUST_TOOLCHAIN --target aarch64-linux-android" >&2; exit 1; fi
export RUSTUP_TOOLCHAIN=$RUST_TOOLCHAIN
# Rust panic locations name each crate's source path: map the Cargo registry
# and the build directory out, as -ffile-prefix-map does for C/C++. Set for
# the Android target only: plain RUSTFLAGS would silently replace any
# rustflags a .cargo/config.toml sets.
CARGO_HOME_DIR=${CARGO_HOME:-$HOME/.cargo}
case "$CARGO_HOME_DIR$WORK" in *' '*)
  echo "rustflags cannot carry a path with a space: $CARGO_HOME_DIR, $WORK" >&2; exit 1;; esac
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="--remap-path-prefix=$CARGO_HOME_DIR=/cargo --remap-path-prefix=$WORK=."

# ORT 1.32.0 headers + library: the pin the package ships on every host.
if [ ! -f ort/jni/arm64-v8a/libonnxruntime.so ]; then
  mkdir -p ort && curl -sfL -o ort/ort.aar "$ORT_AAR_URL"
  echo "$ORT_AAR_SHA256  ort/ort.aar" | sha256sum -c -
  (cd ort && unzip -qo ort.aar 'headers/*' 'jni/arm64-v8a/*')
fi

(cd src && CMAKE_BUILD_PARALLEL_LEVEL="$JOBS" python3 build.py --android --android_api=$API \
  --android_home="$ANDROID_HOME" --android_ndk_path="$NDK" \
  --android_abi=arm64-v8a --config=Release \
  --skip_wheel --skip_examples --ort_home="$WORK/ort" --use_guidance \
  --cmake_extra_defines ENABLE_TELEMETRY=OFF \
    "FETCHCONTENT_SOURCE_DIR_ONNXRUNTIME_EXTENSIONS=$WORK/onnxruntime-extensions" \
    "CMAKE_C_FLAGS=-ffile-prefix-map=$WORK=." \
    "CMAKE_CXX_FLAGS=-ffile-prefix-map=$WORK=." \
  --update --build)

LIB=src/build/Android/Release/libonnxruntime-genai.so

check_lib "$LIB"

rm -rf stage && mkdir -p stage/jni/arm64-v8a
cp "$LIB" stage/jni/arm64-v8a/
if grep -aqF "$WORK" "$LIB"; then
  echo "the build directory is still in $LIB" >&2; exit 1; fi
if grep -aqF "$HOME" "$LIB"; then
  echo "the home directory ($HOME) is still in $LIB" >&2; exit 1; fi

rm -f "$ZIP"
(cd stage && zip -qXr "../$ZIP" jni)
sha256sum "$ZIP"
