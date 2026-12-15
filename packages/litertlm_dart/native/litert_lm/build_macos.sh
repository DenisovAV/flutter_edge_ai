#!/bin/bash
# Build libLiteRtLm.dylib for macOS arm64 from LiteRT-LM source.
#
# Prerequisites:
#   - Bazel (via bazelisk): brew install bazelisk
#   - Xcode command line tools
#   - Git LFS: brew install git-lfs
#
# Usage:
#   ./build_macos.sh [ref]
#   ./build_macos.sh d5077e4e       # main 0.21.0-dev.20261214 (the default)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PREBUILT_DIR="$SCRIPT_DIR/prebuilt/macos_arm64"
LITERT_LM_DIR="${LITERT_LM_DIR:-/tmp/LiteRT-LM}"
DEFAULT_REF="d5077e4e9809a4a993440f73af7285f0b3678a68"   # main, 0.21.0-dev.20261214
VERSION="${1:-}"

# Since v0.18.0 the WORKSPACE registers the Android NDK toolchain whenever
# ANDROID_NDK_HOME is set, even for an Apple build — and a value pointing at an
# NDK that is no longer installed fails analysis ("can't readdir(), not a
# directory"). This build needs no NDK.
unset ANDROID_NDK_HOME

echo "=== Building libLiteRtLm.dylib for macOS arm64 ==="

# 1. Clone or update LiteRT-LM
if [ -d "$LITERT_LM_DIR" ]; then
  echo "Updating $LITERT_LM_DIR..."
  cd "$LITERT_LM_DIR"
  # --force so a tag that moved upstream (e.g. v0.11.0 itself was retagged
  # while we waited for accelerator fixes) doesn't abort the fetch.
  git fetch --tags --force origin
else
  echo "Cloning LiteRT-LM..."
  git clone https://github.com/google-ai-edge/LiteRT-LM "$LITERT_LM_DIR"
  cd "$LITERT_LM_DIR"
fi

# 2. Checkout version
TARGET_REF="${VERSION:-$DEFAULT_REF}"
echo "Checking out $TARGET_REF..."
git checkout -f "$TARGET_REF"

echo "Building from: $(git log --oneline -1)"

# 3. Ensure cc_binary(linkshared=True) target exists in c/BUILD
if ! grep -q '"libLiteRtLm.dylib"' c/BUILD; then
  echo "Adding shared library target to c/BUILD..."
  cat >> c/BUILD << 'BUILDEOF'

cc_binary(
    name = "libLiteRtLm.dylib",
    linkshared = True,
    visibility = ["//visibility:public"],
    deps = [":engine"],
)
BUILDEOF
fi

# 3b. Apply C API patch (adds set_max_num_images, set_litert_dispatch_lib_dir,
# 6-arg conversation_config_create, etc). git checkout above resets the
# source tree, so we re-apply on every build. Use SCRIPT_DIR captured
# at top of file (we are now in $LITERT_LM_DIR after cd above).
# Section 34 is Android's alone: never inherit LITERTLM_KERNEL_WG_PATCH=1.
LITERTLM_KERNEL_WG_PATCH=0 bash "$SCRIPT_DIR/patch_c_api.sh" "$LITERT_LM_DIR"

# 4. No prebuilt companion. Up to native-v0.19.1 this pulled Google's prebuilt
# libGemmaModelConstraintProvider (FST tool-call constraints) from upstream's
# LFS prebuilt/ and checked its Constraint ABI against the source. From
# native-v0.20.0 the tool-call constraints are built with LLGuidance from
# source (patch_c_api.sh section 29), so libLiteRtLm links no provider and none
# ships; the check after the build refuses a libLiteRtLm that still names one.
# The LFS pull stays for upstream's other prebuilt (Dawn), which a target of
# the tree may name; the provider it also pulls is linked by nothing.
echo "Pulling LFS files..."
git lfs pull --include="prebuilt/macos_arm64/*"
grep -q 'llg_constraint_provider_or_noop' runtime/conversation/model_data_processor/gemma_data_processor.bzl || {
  echo "ERROR: the Gemma data processors no longer link LLGuidance (patch_c_api.sh section 29)." >&2
  exit 1
}

# 5. Build
echo "Building with Bazel..."
# From LiteRT-LM v0.19.0 the GPU accelerator and the TopK samplers are linked
# into libLiteRtLm on Apple. macOS defaults to ML Drift WebGPU, which makes
# libLiteRtLm NEED libwebgpu_dawn.dylib; Metal keeps it to Metal, the backend
# we ship on macOS. Older trees have no such flag.
GPU_FLAG=()
if grep -q 'name = "gpu_accelerator"' runtime/executor/BUILD 2>/dev/null; then
  GPU_FLAG=(--//runtime/executor:gpu_accelerator="${MACOS_GPU_ACCELERATOR:-metal}")
fi
bazelisk build -c opt --strip=always --config=macos_arm64 "${GPU_FLAG[@]}" \
  --linkopt=-Wl,-headerpad_max_install_names '//c:libLiteRtLm.dylib'

# 6. Copy to prebuilt
BUILT_LIB="bazel-bin/c/libLiteRtLm.dylib"
if [ ! -f "$BUILT_LIB" ]; then
  echo "ERROR: Build output not found: $BUILT_LIB"
  exit 1
fi

mkdir -p "$PREBUILT_DIR"

# Fix install_name and add rpath for framework bundle layout
cp "$BUILT_LIB" "$PREBUILT_DIR/libLiteRtLm.dylib"
chmod +w "$PREBUILT_DIR/libLiteRtLm.dylib"
install_name_tool -id @rpath/libLiteRtLm.dylib "$PREBUILT_DIR/libLiteRtLm.dylib"
install_name_tool -add_rpath '@loader_path/../../..' "$PREBUILT_DIR/libLiteRtLm.dylib" 2>/dev/null || true

# No companion library ships. Up to native-v0.19.1 Google's prebuilt Gemma
# constraint provider and Metal accelerator were copied here. From
# native-v0.20.0 the tool-call constraints come from LLGuidance (patch_c_api.sh
# section 29) and libLiteRtLm links the Metal accelerator in
# (runtime/executor:default_static_gpu_accelerator, set by
# LiteRtStaticLinkedAcceleratorGpuDef when the library loads), which LiteRT's
# gpu_registry registers before it dlopens anything (0.20 migration decision
# D1). Stale copies are removed.
rm -f "$PREBUILT_DIR/libLiteRtMetalAccelerator.dylib" "$PREBUILT_DIR/libLiteRtLmMetalAccelerator.dylib" \
  "$PREBUILT_DIR/libGemmaModelConstraintProvider.dylib"

# 7. Build stream proxy
echo "Building stream proxy..."
# -mmacosx-version-min is not optional: without it clang stamps LC_BUILD_VERSION
# with the *build host's* OS, so the bundle's minimum silently tracks whichever
# Mac produced it (native-v0.14.0 shipped minos 26.0 this way). Pin it to 11.0 to
# match libLiteRtLm.dylib, which sets the bundle's real floor. build_ios.sh does
# the equivalent in step 8b via `vtool -set-build-version`; macOS had no such step.
clang -shared -o "$PREBUILT_DIR/libStreamProxy.dylib" \
  -arch arm64 \
  -mmacosx-version-min=11.0 \
  -install_name @rpath/libStreamProxy.dylib \
  -Wl,-headerpad_max_install_names \
  "$SCRIPT_DIR/stream_proxy.c"

# 7b. Apple Core AI dispatch (NpuStack.appleCoreAi, experimental), from the
# LiteRT revision this tree's WORKSPACE pins (LITERT_REF), built in this
# tree's own `litert` external repository so that it carries the same LiteRT
# patches as libLiteRtLm (patch_c_api.sh). LiteRT-LM links no Core AI dispatch
# itself, and upstream ships none; the target exists from LiteRT a5d835ce.
# - HERMETIC_PYTHON_VERSION: this tree's .bazelrc sets one (3.13 at
#   20a7fbbf and 9fb36391), which the target builds with; COREAI_HERMETIC_PYTHON overrides
#   it (a standalone LiteRT checkout at a5d835ce needed 3.12, 2026-12-07).
#   Overriding it here re-fetches Python and every pip repository.
# - Exports: Bazel's dylib exports every global symbol (794 in that build,
#   535 of them Abseil's, plus LiteRT's logger), any of which could interpose
#   with libLiteRtLm's own. LiteRT loads a dispatch through
#   LiteRtDispatchQueryInterface alone (litert/runtime/dispatch/
#   litert_dispatch.cc at a5d835ce; it only looks up the legacy
#   LiteRtDispatchInitialize to warn), so that is the one export
#   (apple_coreai_dispatch.exports). Passed as --linkopt; the check below
#   fails the build if the link did not take it.
# - minos 27.0 comes from the target (minimum_os_version): it weak-links
#   Core AI, which exists from macOS 27. An app with a lower deployment target
#   carries it and loads it only after the device probe.
# - -headerpad_max_install_names: Native Assets rewrites install names.
COREAI_DISPATCH='libLiteRtDispatch_AppleCoreAI.dylib'
COREAI_TARGET='@litert//litert/vendors/apple_coreai/dispatch:libLiteRtDispatch_AppleCoreAI_dylib'
COREAI_EXPORTS="$SCRIPT_DIR/apple_coreai_dispatch.exports"
LITERT_PIN="$(sed -n 's/^LITERT_REF = "\([0-9a-f]*\)".*/\1/p' WORKSPACE | head -1)"
if [ -z "$LITERT_PIN" ]; then
  echo "ERROR: LITERT_REF not found in $LITERT_LM_DIR/WORKSPACE" >&2
  exit 1
fi
echo "Building the Apple Core AI dispatch from LiteRT $LITERT_PIN..."
COREAI_FLAGS=(
  -c opt --config=macos_arm64
  ${COREAI_HERMETIC_PYTHON:+--repo_env=HERMETIC_PYTHON_VERSION="$COREAI_HERMETIC_PYTHON"}
  "--linkopt=-Wl,-exported_symbols_list,$COREAI_EXPORTS"
  --linkopt=-Wl,-headerpad_max_install_names
)
bazelisk build "${COREAI_FLAGS[@]}" "$COREAI_TARGET"
BUILT_COREAI="$(bazelisk cquery "${COREAI_FLAGS[@]}" --output=files "$COREAI_TARGET" 2>/dev/null | grep -E "/$COREAI_DISPATCH\$" | head -1)"
if [ -z "$BUILT_COREAI" ] || [ ! -f "$BUILT_COREAI" ]; then
  echo "ERROR: Build output not found for $COREAI_TARGET" >&2
  exit 1
fi
cp "$BUILT_COREAI" "$PREBUILT_DIR/$COREAI_DISPATCH"
chmod +w "$PREBUILT_DIR/$COREAI_DISPATCH"
install_name_tool -id "@rpath/$COREAI_DISPATCH" "$PREBUILT_DIR/$COREAI_DISPATCH"

# 8. Verify
echo ""
echo "=== Verification ==="
# The Mach-O header must leave room for the install names and rpaths Native
# Assets and `flutter test` write (upstream aec2e807 for its own //c:litert-lm,
# LiteRT-LM #4965): a 64-byte pad fails install_name_tool on a long path. The
# libLiteRtLm target here is this script's (or section 1's), not upstream's,
# so it gets the flag through --linkopt and this check proves it took.
check_header_room() {
  # -headerpad_max_install_names reserves MAXPATHLEN (1024) bytes per dylib
  # path command (LC_ID_DYLIB, LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB,
  # LC_REEXPORT_DYLIB) and nothing for LC_RPATH (measured on the shipped
  # dylibs). An LC_RPATH this script adds after the link
  # (install_name_tool -add_rpath) takes its room from that padding, so the
  # rpath commands' sizes are allowed for. A trial install_name_tool with a
  # short name passes on the natural slack ld64 often leaves (the iOS device
  # __text sits on a 16 KiB boundary), so the free space is measured instead.
  local lib="$1" sizeofcmds text_offset slack required
  sizeofcmds="$(otool -h "$lib" | awk 'NR == 4 { print $7 }')"
  text_offset="$(otool -l "$lib" | awk '/sectname __text/ { f = 1 } f && $1 == "offset" { print $2; exit }')"
  required="$(otool -l "$lib" | awk '
    $1 == "cmd" { cmd = $2 }
    $1 == "cmdsize" && (cmd == "LC_ID_DYLIB" || cmd == "LC_LOAD_DYLIB" || cmd == "LC_LOAD_WEAK_DYLIB" || cmd == "LC_REEXPORT_DYLIB") { n++ }
    $1 == "cmdsize" && cmd == "LC_RPATH" { rp += $2 }
    END { print n * 1024 - rp }')"
  slack=$((text_offset - sizeofcmds - 32))
  if [ -z "$sizeofcmds" ] || [ -z "$text_offset" ] || [ "$slack" -lt "$required" ]; then
    echo "ERROR: $lib leaves $slack bytes after its load commands; -headerpad_max_install_names would leave at least $required (did the flag reach the link?)" >&2
    exit 1
  fi
  echo "  $(basename "$lib"): header room $slack bytes (at least $required with -headerpad_max_install_names)"
}
# The GPU accelerator is linked into libLiteRtLm: loading the library must set
# LiteRtStaticLinkedAcceleratorGpuDef, which gpu_registry registers before it
# tries any library. A build that lost it would dlopen a framework no bundle
# carries and run the GPU on the CPU with no error, so this loads the library
# for real and reads the pointer.
# A check that reads a library with `strings … || true` passes on a file
# that is missing or empty; refuse those first.
require_library() {
  if [ ! -s "$1" ]; then
    echo "ERROR: $1 is missing or empty" >&2
    exit 1
  fi
}
check_static_gpu_accelerator() {
  local dir="$1" probe
  require_library "$dir/libLiteRtLm.dylib"
  probe="$(mktemp -d)/static_gpu_probe"
  cat > "$probe.c" << 'CEOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char** argv) {
  void* lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!lib) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
  void** def = (void**)dlsym(lib, "LiteRtStaticLinkedAcceleratorGpuDef");
  if (!def) { fprintf(stderr, "LiteRtStaticLinkedAcceleratorGpuDef is not exported\n"); return 3; }
  if (!*def) { fprintf(stderr, "LiteRtStaticLinkedAcceleratorGpuDef is null after load\n"); return 4; }
  return 0;
}
CEOF
  clang -arch arm64 -o "$probe" "$probe.c"
  if DYLD_LIBRARY_PATH="$dir" "$probe" "$dir/libLiteRtLm.dylib"; then
    echo "  GPU: Metal accelerator statically linked (LiteRtStaticLinkedAcceleratorGpuDef set)"
  else
    echo "ERROR: libLiteRtLm has no statically linked GPU accelerator" >&2
    exit 1
  fi
}
# Every framework libLiteRtLm dlopens by path must be in the bundle. From
# native-v0.20.0 LiteRT's gpu_registry dlopens nothing on Apple
# (patches/litert_gpu_registry_apple.patch), so none should be named at all.
check_dlopened_frameworks() {
  local dir="$1" fw missing=0
  require_library "$dir/libLiteRtLm.dylib"
  for fw in $(strings "$dir/libLiteRtLm.dylib" \
                | grep -oE '@executable_path/(\.\./)?Frameworks/[A-Za-z0-9_]+\.framework/' \
                | sed -E 's|.*Frameworks/([A-Za-z0-9_]+)\.framework/|\1|' | sort -u); do
    if [ -f "$dir/lib$fw.dylib" ]; then
      echo "  dlopen target $fw.framework: lib$fw.dylib present"
    else
      echo "ERROR: libLiteRtLm dlopens $fw.framework but $dir/lib$fw.dylib is missing" >&2
      missing=1
    fi
  done
  # No GPU accelerator library may be named: one that resolved (or, after a
  # failed dlopen, the default lookup) in an app with flutter_litert binds that
  # runtime's accelerator and crashes (patches/litert_gpu_registry_apple.patch). No `grep -q`: under pipefail its
  # early exit SIGPIPEs strings and reads as "not found".
  local foreign
  foreign="$(strings "$dir/libLiteRtLm.dylib" \
    | grep -E 'libLiteRt[A-Za-z]*Accelerator|LiteRt(Lm)?MetalAccelerator' || true)"
  if [ -n "$foreign" ]; then
    echo "ERROR: libLiteRtLm still names another GPU accelerator: $foreign" >&2
    missing=1
  fi
  [ "$missing" -eq 0 ] || exit 1
}
# No constraint provider, linked or named: the tool-call constraints are
# LLGuidance's (patch_c_api.sh section 29). No `grep -q` (pipefail, see above).
check_no_constraint_provider() {
  local dir="$1" named
  require_library "$dir/libLiteRtLm.dylib"
  named="$( { otool -L "$dir/libLiteRtLm.dylib"; strings "$dir/libLiteRtLm.dylib"; } \
    | grep -E 'GemmaModelConstraintProvider' || true)"
  if [ -n "$named" ]; then
    echo "ERROR: libLiteRtLm still links or names the Gemma constraint provider: $named" >&2
    exit 1
  fi
  echo "  constraints: no Gemma constraint provider linked or named (LLGuidance)"
}
# The Core AI dispatch: arm64, minos 27.0, install name @rpath/…, Core AI
# weak-linked, no LiteRT library linked (the dispatch is self-contained),
# LiteRtDispatchQueryInterface the one export, and room in its header for the
# absolute install name Native Assets writes (a copy is renamed to a long
# path, as Flutter's install_name_tool does).
check_coreai_dispatch() {
  local lib="$1/$COREAI_DISPATCH" archs minos id exports weak smoke
  require_library "$lib"
  archs="$(lipo -archs "$lib")"
  [ "$archs" = "arm64" ] || { echo "ERROR: $COREAI_DISPATCH is built for '$archs', not arm64" >&2; exit 1; }
  minos="$(otool -l "$lib" | awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "minos" { print $2; exit }')"
  [ "$minos" = "27.0" ] || { echo "ERROR: $COREAI_DISPATCH has minos '$minos', not 27.0" >&2; exit 1; }
  id="$(otool -D "$lib" | tail -1)"
  [ "$id" = "@rpath/$COREAI_DISPATCH" ] || { echo "ERROR: $COREAI_DISPATCH install name is '$id'" >&2; exit 1; }
  weak="$(otool -l "$lib" | awk '/LC_LOAD_WEAK_DYLIB/ { f = 1 } f && $1 == "name" { print $2; f = 0 }' | grep -E '/CoreAI\.framework/' || true)"
  [ -n "$weak" ] || { echo "ERROR: $COREAI_DISPATCH does not weak-link Core AI" >&2; exit 1; }
  if otool -L "$lib" | tail -n +2 | grep -v "/$COREAI_DISPATCH " | grep -E 'libLiteRt' ; then
    echo "ERROR: $COREAI_DISPATCH links a LiteRT library" >&2; exit 1
  fi
  exports="$(nm -gU "$lib" | awk '{ print $NF }' | sort -u | tr '\n' ' ')"
  if [ "$exports" != "_LiteRtDispatchQueryInterface " ]; then
    echo "ERROR: $COREAI_DISPATCH must export _LiteRtDispatchQueryInterface only; it exports: $exports" >&2
    echo "       (did --linkopt reach the macos_dylib link? Otherwise add exported_symbols_lists to the target.)" >&2
    exit 1
  fi
  smoke="$(mktemp -d)/$COREAI_DISPATCH"
  cp "$lib" "$smoke"
  if ! install_name_tool -id "$(dirname "$smoke")/$(printf 'x%.0s' $(seq 1 200))/$COREAI_DISPATCH" "$smoke"; then
    echo "ERROR: $COREAI_DISPATCH has no header room for an absolute install name" >&2
    exit 1
  fi
  rm -f "$smoke"; rmdir "$(dirname "$smoke")"
  echo "  Core AI dispatch: arm64, minos 27.0, Core AI weak, exports LiteRtDispatchQueryInterface only (LiteRT $LITERT_PIN)"
}
check_static_gpu_accelerator "$PREBUILT_DIR"
check_dlopened_frameworks "$PREBUILT_DIR"
check_header_room "$PREBUILT_DIR/libLiteRtLm.dylib"
check_no_constraint_provider "$PREBUILT_DIR"
check_coreai_dispatch "$PREBUILT_DIR"
echo "Symbols:"
nm -gU "$PREBUILT_DIR/libLiteRtLm.dylib" | grep "litert_lm_engine_create" | head -2
echo ""
echo "Files:"
ls -lh "$PREBUILT_DIR/"
echo ""
echo "=== Done ==="
echo "Version: $(git describe --tags --always)"
