#!/usr/bin/env bash
# verify_tarball_manifest.sh — release gate that catches DROPPED native files.
#
# THE BUG THIS PREVENTS (native-v0.13.1, 1.0.0): rebuilding native for a new
# LiteRT-LM version silently shipped WITHOUT the manually-built NPU add-on
# stacks — android lost 11 Qualcomm/QNN libs, windows lost 12 Intel OpenVino/
# TBB files. `PreferredBackend.npu` broke on both. Nothing caught it: the
# release skill's "dylibs changed?" step diffs a GITIGNORED prebuilt/ dir, and
# the FFI gate only exercises GPU/CPU, never NPU. So the only safety net is
# comparing the NEW tarball's file-list against the LAST PUBLISHED tag.
#
# What it does: for every litertlm-<plat>.tar.gz you are about to publish, it
# downloads the same archive from the previous tag and DIFFS the file lists.
# Any file present in the old tag but MISSING in the new one is a hard FAIL
# (exit 1) — unless explicitly allow-listed via INTENTIONAL_DROPS.
#
# Usage:
#   ./verify_tarball_manifest.sh <DIST_DIR> <PREV_TAG>
#   ./verify_tarball_manifest.sh "$DIST" native-v0.13.1
#
# Intentional removals (e.g. you really meant to drop a lib) go in
# INTENTIONAL_DROPS below, one "plat:filename" per line, with a comment saying
# why. An empty/default list means "nothing may disappear".

set -euo pipefail

DIST_DIR="${1:?usage: verify_tarball_manifest.sh <DIST_DIR> <PREV_TAG>}"
PREV_TAG="${2:?usage: verify_tarball_manifest.sh <DIST_DIR> <PREV_TAG>}"
REPO="${FLUTTER_GEMMA_REPO:-DenisovAV/flutter_edge_ai}"

# Allow-list of files that are INTENTIONALLY removed in this release.
# Format: "<platform>:<basename>" (e.g. "android_arm64:libQnnHtp.so").
# Keep this EMPTY unless you are deliberately dropping a file — every entry
# needs a comment explaining why, so the gate stays meaningful.
INTENTIONAL_DROPS=(
  # native-v0.17.0: #437 stages release TBB only. native-v0.16.0 was packed
  # before it landed and still carried the parallel debug set.
  "windows_x86_64:tbb12_debug.dll"
  "windows_x86_64:tbbbind_2_5_debug.dll"
  "windows_x86_64:tbbmalloc_debug.dll"
  "windows_x86_64:tbbmalloc_proxy_debug.dll"
  # native-v0.18.0: all three list libwebgpu_dawn.so in NEEDED, and Dawn was
  # never in the Android bundle, so none of them could load (~18 MB per APK).
  # Android GPU is OpenCL only, as in Google's own Android SDKs.
  "android_arm64:libLiteRtGpuAccelerator.so"
  "android_arm64:libLiteRtWebGpuAccelerator.so"
  "android_arm64:libLiteRtTopKWebGpuSampler.so"
  # native-v0.19.0-a: patch_c_api.sh section 20 builds no GPU sampler on Linux
  # and Windows (the fused WebGPU sampler crashed GPU engine create there);
  # LiteRT-LM samples on the CPU and the logits stay on the GPU. The sampler
  # library would never be loaded.
  "linux_x86_64:libLiteRtTopKWebGpuSampler.so"
  "linux_arm64:libLiteRtTopKWebGpuSampler.so"
  "windows_x86_64:LiteRtTopKWebGpuSampler.dll"
  "windows_x86_64:libLiteRtTopKWebGpuSampler.dll"
  # native-v0.19.0-a: libLiteRtLm.so links the OpenCL accelerator and sampler
  # in (section 19); Adreno 830 and Mali-G715 run the GPU without the separate
  # libraries with the same results (DDP, 2026-11-04).
  "android_arm64:libLiteRtOpenClAccelerator.so"
  "android_arm64:libLiteRtTopKOpenClSampler.so"
  # native-v0.18.0: the QNN runtime left the bundle. Qualcomm licenses it for
  # redistribution only inside an application, so an app opts in with
  # `qualcomm_npu: true` and its build hook fetches com.qualcomm.qti:qnn-runtime
  # from Maven. The dispatch stays — it is LiteRT's, built from source.
  "android_arm64:libQnnHtp.so"
  "android_arm64:libQnnSystem.so"
  "android_arm64:libQnnHtpV73Stub.so"
  "android_arm64:libQnnHtpV75Stub.so"
  "android_arm64:libQnnHtpV79Stub.so"
  "android_arm64:libQnnHtpV81Stub.so"
  "android_arm64:libQnnHtpV73Skel.so"
  "android_arm64:libQnnHtpV75Skel.so"
  "android_arm64:libQnnHtpV79Skel.so"
  "android_arm64:libQnnHtpV81Skel.so"
  # native-v0.18.0: upstream's Metal accelerator ships renamed to
  # libLiteRtLmMetalAccelerator.dylib. flutter_litert embeds a
  # LiteRtMetalAccelerator.framework for its own LiteRT, an app bundle holds
  # one framework per name, and ours silently replaced theirs.
  "ios_arm64:libLiteRtMetalAccelerator.dylib"
  "ios_sim_arm64:libLiteRtMetalAccelerator.dylib"
  "macos_arm64:libLiteRtMetalAccelerator.dylib"
  # native-v0.20.0 (decision D1): the Metal accelerator companion is gone.
  # LiteRT-LM v0.20.0 removed the prebuilt it was renamed from (c57b9ae0), and
  # libLiteRtLm has linked a static Metal accelerator since v0.19.0, which
  # LiteRT's gpu_registry registers before it looks for any library.
  "ios_arm64:libLiteRtLmMetalAccelerator.dylib"
  "ios_sim_arm64:libLiteRtLmMetalAccelerator.dylib"
  "macos_arm64:libLiteRtLmMetalAccelerator.dylib"
  # native-v0.20.0: upstream deleted libwebgpu_dawn.dll (cea62fa2). Dawn
  # ships once, as webgpu_dawn.dll, which the accelerator imports (a
  # delay-load through runtime/components/BUILD's stub import library).
  "windows_x86_64:libwebgpu_dawn.dll"
  # native-v0.20.0: Google's prebuilt Gemma constraint provider (FST) is
  # gone. The tool-call constraints are built with LLGuidance from source
  # (upstream since d5077e4e, patch_c_api.sh section 29 before) and libLiteRtLm links no provider; FORBIDDEN
  # below keeps a stale copy out of every archive.
  "android_arm64:libGemmaModelConstraintProvider.so"
  "ios_arm64:libGemmaModelConstraintProvider.dylib"
  "ios_sim_arm64:libGemmaModelConstraintProvider.dylib"
  "macos_arm64:libGemmaModelConstraintProvider.dylib"
  "linux_x86_64:libGemmaModelConstraintProvider.so"
  "linux_arm64:libGemmaModelConstraintProvider.so"
  "windows_x86_64:libGemmaModelConstraintProvider.dll"
  "windows_x86_64:GemmaModelConstraintProvider.dll"
)

_is_intentional() {
  local key="$1"
  for d in "${INTENTIONAL_DROPS[@]:-}"; do
    [[ "$d" == "$key" ]] && return 0
  done
  return 1
}

PREV_DL="$(mktemp -d)"
# ONE trap for every temp dir. bash REPLACES an EXIT trap rather than adding to
# it, so the later `trap ... EXIT` for the alignment scan used to silently
# disinherit this one — every successful run left the previous tag's archives
# behind, ~250 MB a time, forever.
align_tmp=""
trap 'rm -rf "$PREV_DL" ${align_tmp:+"$align_tmp"}' EXIT

echo "==> Verifying new tarballs in $DIST_DIR against previous tag $PREV_TAG"
echo "    repo: $REPO"
echo

# Enumerate the previous tag's assets ONCE, up front. Failing to read this list
# is a failure to LEARN what shipped last time — it is NOT evidence that a file
# is absent, so it must never be reported as a skip. Hard-fail instead.
if ! prev_assets="$(gh release view "$PREV_TAG" --repo "$REPO" \
      --json assets --jq '.assets[].name' 2>&1)"; then
  echo "❌ Cannot read the asset list of $PREV_TAG from $REPO." >&2
  echo "   gh said: $prev_assets" >&2
  echo "   This gate compares against that tag, so it cannot run at all." >&2
  echo "   Fix access (gh auth status) or the tag name, then re-run." >&2
  echo "   Do NOT publish on the strength of a check that did not execute." >&2
  exit 2
fi

_prev_has() {
  printf '%s\n' "$prev_assets" | grep -qxF "$1"
}

# One shot used to be enough until a 98 MB windows_x86_64 timed out and failed
# the whole gate on native-v0.17.1. Retry, then let the caller fail closed — a
# platform we could not diff must never read as a pass.
_download_prev() {
  local name="$1" attempt
  for attempt in 1 2 3; do
    if gh release download "$PREV_TAG" --repo "$REPO" --pattern "$name" \
          --dir "$PREV_DL" --clobber >/dev/null 2>&1; then
      return 0
    fi
    sleep $((attempt * 5))
  done
  return 1
}

# The diff below is only as good as the archive it compares against, and a zero
# exit from `gh` says nothing about WHICH bytes arrived — `--clobber` only means
# "overwrite". Hand this script the NEW archive under the OLD name and the list
# diff compares a file with itself, prints "no files dropped", and green-lights
# a release that dropped everything. So verify against the tag's own sums.
PREV_SUMS="checksums_litertlm.txt"
if ! _prev_has "$PREV_SUMS"; then
  echo "❌ $PREV_TAG publishes no $PREV_SUMS, so nothing downloaded from it" >&2
  echo "   can be verified, and an unverified archive cannot prove anything" >&2
  echo "   about a dropped native library. Re-release the tag with sums." >&2
  exit 2
fi
if ! _download_prev "$PREV_SUMS"; then
  echo "❌ Cannot download $PREV_SUMS from $PREV_TAG after three attempts." >&2
  echo "   Do NOT publish on the strength of a check that did not execute." >&2
  exit 2
fi

fail=0
checked=0
skipped=0

for new in "$DIST_DIR"/litertlm-*.tar.gz; do
  [[ -e "$new" ]] || { echo "No litertlm-*.tar.gz found in $DIST_DIR" >&2; exit 2; }
  base="$(basename "$new")"                 # litertlm-android_arm64.tar.gz
  plat="${base#litertlm-}"; plat="${plat%.tar.gz}"

  # Two different outcomes used to collapse into one skip here. Keep them apart:
  # "the previous tag has no such asset" is a legitimate skip (new platform),
  # while "the asset is listed but would not download" means we cannot compare —
  # a hard failure, not a pass.
  if ! _prev_has "$base"; then
    echo "  [skip] $plat — '$base' is not an asset of $PREV_TAG (new platform)"
    skipped=$((skipped + 1))
    continue
  fi

  if ! _download_prev "$base"; then
    echo "  [FAIL] $plat — '$base' IS an asset of $PREV_TAG but would not download."
    echo "         Cannot diff it, so this run proves nothing about $plat."
    fail=1
    continue
  fi

  want_sum="$(awk -v f="$base" '$2 == f { print $1 }' "$PREV_DL/$PREV_SUMS")"
  got_sum="$(shasum -a 256 "$PREV_DL/$base" | awk '{ print $1 }')"
  if [[ -z "$want_sum" || "$want_sum" != "$got_sum" ]]; then
    echo "  [FAIL] $plat — what we downloaded is not what $PREV_TAG published."
    if [[ -z "$want_sum" ]]; then
      echo "         $PREV_SUMS of $PREV_TAG has no line for '$base'."
    else
      echo "         expected $want_sum"
      echo "         got      $got_sum"
    fi
    echo "         Diffing against it would prove nothing about $plat."
    fail=1
    continue
  fi

  checked=$((checked + 1))
  # Normalise a leading `./` (the `tar -C dir .` layout) and drop directory
  # entries and blanks — they aren't files. Without the normalisation a
  # `./`-prefixed archive diffs wholesale against a non-`./` one.
  #
  # Compare FULL PATHS, not basenames. `xargs -n1 basename` used to flatten the
  # tree, so `./libQnnHtp.so` -> `./nested/libQnnHtp.so` read as "no files
  # dropped" plus a reassuring "new files (ok): nested" — while the hook's flat
  # extraction would no longer find it. A relocation is a drop.
  _list() {
    tar -tzf "$1" \
      | sed 's|^\./||' \
      | grep -vE '/$' \
      | grep -vE '^\.?$' \
      | sort -u
  }
  old_list="$(_list "$PREV_DL/$base")"
  new_list="$(_list "$new")"

  # Files in OLD but not in NEW = dropped.
  dropped="$(comm -23 <(printf '%s\n' "$old_list") <(printf '%s\n' "$new_list"))"
  added="$(comm -13 <(printf '%s\n' "$old_list") <(printf '%s\n' "$new_list"))"

  if [[ -n "$added" ]]; then
    echo "  [info] $plat — new files (ok): $(echo "$added" | tr '\n' ' ')"
  fi

  if [[ -z "$dropped" ]]; then
    echo "  [ok]   $plat — no files dropped"
    continue
  fi

  # Some files dropped — fail unless every one is allow-listed.
  local_fail=0
  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    if _is_intentional "$plat:$f"; then
      echo "  [allow] $plat — intentionally dropped: $f"
    else
      echo "  [FAIL] $plat — MISSING from new tarball: $f"
      local_fail=1
    fi
  done <<< "$dropped"

  [[ $local_fail -eq 1 ]] && fail=1
done

# The loop above walks the NEW tarballs, so a platform that vanished entirely
# is invisible to it: pack only windows when the previous tag had windows and
# android, and it reports "1 platform(s) compared" and exits 0. That is the same
# defect the gate exists to catch, one level up — "android was never rebuilt"
# instead of "a file inside android went missing". Walk the other direction too.
missing_plat=0
while IFS= read -r asset; do
  [[ "$asset" == litertlm-*.tar.gz ]] || continue
  if [[ ! -e "$DIST_DIR/$asset" ]]; then
    plat="${asset#litertlm-}"; plat="${plat%.tar.gz}"
    echo "  [FAIL] $plat — '$asset' is in $PREV_TAG but was not packed at all."
    echo "         The platform was not rebuilt, or packing skipped it."
    missing_plat=1
  fi
done <<< "$prev_assets"
[[ $missing_plat -eq 1 ]] && fail=1

# What must, and must not, be inside each NEW tarball — whatever the previous
# tag held. The drop check above only sees files that disappeared, so a file
# that should have gone but was left behind in prebuilt/ passes it silently;
# and INTENTIONAL_DROPS lets an old name vanish without proving its replacement
# arrived. For these files that is a licence or a correctness problem.
FORBIDDEN=(
  # Qualcomm licenses the QNN runtime for redistribution inside an application
  # only; since native-v0.18.0 apps fetch it through `qualcomm_npu` (Linux
  # arm64: from the QAIRT SDK zip, since native-v0.18.0-c).
  "android_arm64:libQnn*"
  "linux_arm64:libQnn*"
  # Google's MediaTek dispatch is built against MediaTek's NeuroPilot SDK,
  # whose licence allows it only inside an application: apps fetch it through
  # `mediatek_npu`, and the hook stores it under this name beside our adapter
  # (libLiteRtDispatch_MediaTek.so, REQUIRED below). Its compiler plugin is
  # never bundled.
  "android_arm64:libmtk_litert_dispatch_legacy.so"
  "android_arm64:libLiteRtCompilerPlugin_MediaTek*"
  # Linked into libLiteRtLm.so: the OpenCL accelerator and sampler since
  # native-v0.19.0-a (section 19), upstream's OpenCL + OpenGL accelerator from
  # native-v0.20.0 (decision D2, LiteRT-LM 6cf79561). A separate copy of any
  # would be a second GPU accelerator in the process.
  "android_arm64:libLiteRtOpenClAccelerator.so"
  "android_arm64:libLiteRtTopKOpenClSampler.so"
  "android_arm64:libLiteRtClGlAccelerator.so"
  # Need libwebgpu_dawn.so, which no Android bundle carries (native-v0.18.0).
  "android_arm64:libLiteRtGpuAccelerator.so"
  "android_arm64:libLiteRtWebGpuAccelerator.so"
  "android_arm64:libLiteRtTopKWebGpuSampler.so"
  # Our build of ML Drift's TopK WebGPU sampler crashed the first GPU decode
  # on Linux and Windows (patch_c_api.sh section 20): CPU sampling there.
  "linux_x86_64:libLiteRtTopKWebGpuSampler.so"
  "linux_arm64:libLiteRtTopKWebGpuSampler.so"
  "windows_x86_64:libLiteRtTopKWebGpuSampler.dll"
  # Upstream's name, which flutter_litert's framework also uses (native-v0.18.0).
  "ios_arm64:libLiteRtMetalAccelerator.dylib"
  "ios_sim_arm64:libLiteRtMetalAccelerator.dylib"
  "macos_arm64:libLiteRtMetalAccelerator.dylib"
  # Decision D1 (native-v0.20.0): no Metal accelerator companion. A copy
  # left in prebuilt/ would be a second ML Drift Metal in the process beside
  # the static one in libLiteRtLm. The SwiftPM zips are checked below.
  "ios_arm64:libLiteRtLmMetalAccelerator.dylib"
  "ios_sim_arm64:libLiteRtLmMetalAccelerator.dylib"
  "macos_arm64:libLiteRtLmMetalAccelerator.dylib"
  # Retired by upstream (cea62fa2): a stale Dawn under the old name proves
  # nothing about the webgpu_dawn.dll the accelerator imports.
  "windows_x86_64:libwebgpu_dawn.dll"
  # native-v0.20.0: no Gemma constraint provider in any archive. The
  # tool-call constraints are LLGuidance's, compiled into libLiteRtLm
  # (upstream since d5077e4e, patch_c_api.sh section 29 before); a copy left in prebuilt/ is dead weight that
  # an older hook would still bundle. The SwiftPM zips are checked below.
  "android_arm64:*GemmaModelConstraintProvider*"
  "ios_arm64:*GemmaModelConstraintProvider*"
  "ios_sim_arm64:*GemmaModelConstraintProvider*"
  "macos_arm64:*GemmaModelConstraintProvider*"
  "linux_x86_64:*GemmaModelConstraintProvider*"
  "linux_arm64:*GemmaModelConstraintProvider*"
  "windows_x86_64:*GemmaModelConstraintProvider*"
  # NVIDIA TensorRT-RTX (NpuStack.nvidiaTensorRtRtx): NVIDIA's TensorRT for
  # RTX and CUDA runtimes reach users only inside an app that sets
  # `nvidia_npu` (the hook fetches them from NVIDIA's PyPI wheels: the
  # TensorRT-RTX SLA and the CUDA EULA allow distribution only as
  # incorporated into an application), never in any archive of this release.
  "android_arm64:*tensorrt_rtx*"
  "android_arm64:*cudart*"
  "ios_arm64:*tensorrt_rtx*"
  "ios_arm64:*cudart*"
  "ios_sim_arm64:*tensorrt_rtx*"
  "ios_sim_arm64:*cudart*"
  "macos_arm64:*tensorrt_rtx*"
  "macos_arm64:*cudart*"
  "linux_x86_64:*tensorrt_rtx*"
  "linux_x86_64:*cudart*"
  "linux_arm64:*tensorrt_rtx*"
  "linux_arm64:*cudart*"
  "windows_x86_64:*tensorrt_rtx*"
  "windows_x86_64:*cudart*"
  # LiteRT's NVIDIA dispatch and compiler plugin ship in their own asset,
  # litertlm-nvidia-<platform>.tar.gz (REQUIRED below), which the hook
  # fetches only with `nvidia_npu`, as GPU_ARTISAN's library: never in the
  # base archives every build downloads (170 MB that cannot load without
  # NVIDIA's runtime). Under LiteRT's own names they must never sit beside
  # Intel's LiteRtDispatch.dll: LiteRT loads the first dispatch it finds, and
  # the runtime stages NVIDIA's into a directory of its own
  # (prepareNvidiaDispatchDir). CI builds them under those names
  # (trt-rtx-dispatch-trial.yml); the asset renames them.
  "linux_x86_64:libLiteRtNvidiaDispatch.so"
  "linux_x86_64:libLiteRtNvidiaCompiler.so"
  "windows_x86_64:LiteRtNvidiaDispatch.dll"
  "windows_x86_64:LiteRtNvidiaCompiler.dll"
  "linux_x86_64:libLiteRtDispatch_Nvidia*"
  "linux_x86_64:libLiteRtCompilerPlugin_Nvidia*"
  "windows_x86_64:*LiteRtDispatch_Nvidia*"
  "windows_x86_64:*LiteRtCompilerPlugin_Nvidia*"
  "nvidia-linux_x86_64:*tensorrt_rtx*"
  "nvidia-linux_x86_64:*cudart*"
  "nvidia-linux_x86_64:libLiteRtDispatch_Nvidia*"
  "nvidia-linux_x86_64:libLiteRtCompilerPlugin_Nvidia*"
  "nvidia-windows_x86_64:*tensorrt_rtx*"
  "nvidia-windows_x86_64:*cudart*"
  "nvidia-windows_x86_64:*LiteRtDispatch_Nvidia*"
  "nvidia-windows_x86_64:*LiteRtCompilerPlugin_Nvidia*"
)
REQUIRED=(
  # Google Tensor G5/G6 AOT bundles use LiteRT's generic NPU executor plus
  # this open-source bridge, which late-binds the Pixel system runtime.
  "android_arm64:libLiteRtDispatch_GoogleTensor.so"
  "android_arm64:libLiteRtDispatch_Qualcomm.so"
  # native-v0.19.1-c: our adapter (mediatek_dispatch_compat.c), the
  # versioned dispatch ABI over Google's legacy MediaTek dispatch.
  # check_embedding_exports.py holds every dispatch to that ABI.
  "android_arm64:libLiteRtDispatch_MediaTek.so"
  # native-v0.18.0-c: Qualcomm NPU on Linux arm64 — our dispatch and the
  # libcdsprpc.so shim the QNN Stubs need (build_qualcomm_dispatch.sh).
  "linux_arm64:libLiteRtDispatch_Qualcomm.so"
  "linux_arm64:libcdsprpc.so"
  # Intel's dispatch (NpuStack.intel), in every Windows x64 build: rebuilt
  # from the pin every release, never carried forward unchecked.
  "windows_x86_64:LiteRtDispatch.dll"
  # OpenVINO 2026.4: the NPU plugin loads it by name for blobs that run on
  # Intel's NPU VM runtime. Gemma 4 E2B and Intel's 12B for Panther Lake load
  # without it; it ships because Intel's own kit does, and intelNpuLibs
  # bundles it.
  "windows_x86_64:openvino_intel_npu_vm_runtime.dll"
  # From LiteRT-LM v0.20.0 upstream's prebuilt/ has no LiteRT runtime and no
  # GPU accelerator (c57b9ae0): the Linux and Windows workflows build both
  # from LiteRT at the tag's pin. Dynamic link mode makes them hard runtime
  # dependencies of libLiteRtLm. Linux: checked below to be this build's,
  # not Google's. Dawn stays Google's prebuilt.
  "linux_x86_64:libLiteRt.so"
  "linux_x86_64:libLiteRtWebGpuAccelerator.so"
  "linux_x86_64:libwebgpu_dawn.so"
  "linux_arm64:libLiteRt.so"
  "linux_arm64:libLiteRtWebGpuAccelerator.so"
  "linux_arm64:libwebgpu_dawn.so"
  # Windows ships each LiteRT companion under both names: lib* for the PE
  # imports (LiteRtLm.dll imports libLiteRt.dll), prefixless for Native
  # Assets (LiteRt.dll is what LiteRtBindings and the preload open). Dawn
  # once, as webgpu_dawn.dll.
  "windows_x86_64:libLiteRt.dll"
  "windows_x86_64:LiteRt.dll"
  "windows_x86_64:libLiteRtWebGpuAccelerator.dll"
  "windows_x86_64:LiteRtWebGpuAccelerator.dll"
  "windows_x86_64:webgpu_dawn.dll"
  "windows_x86_64:dxil.dll"
  "windows_x86_64:dxcompiler.dll"
  # native-v0.21.0: Apple Core AI's dispatch (NpuStack.appleCoreAi,
  # experimental), built from the LiteRT pin by build_macos.sh, in every
  # macOS arm64 build. check_embedding_exports.py holds it to the versioned
  # dispatch ABI.
  "macos_arm64:libLiteRtDispatch_AppleCoreAI.dylib"
  # native-v0.21.0-dev.20261205-a: LiteRT's NVIDIA TensorRT-RTX dispatch and
  # compiler plugin (NpuStack.nvidiaTensorRtRtx; Apache-2.0, built from the
  # LiteRT pin against CUDA 12.9 and the TensorRT-RTX 1.7.1.116 SDK, which
  # stay out of every asset), in litertlm-nvidia-<platform>.tar.gz, checked
  # when that asset is in the dist directory (the NVIDIA section below).
  "nvidia-linux_x86_64:libLiteRtNvidiaDispatch.so"
  "nvidia-linux_x86_64:libLiteRtNvidiaCompiler.so"
  "nvidia-windows_x86_64:LiteRtNvidiaDispatch.dll"
  "nvidia-windows_x86_64:LiteRtNvidiaCompiler.dll"
)
echo
echo "==> Checking files that must, and must not, ship"
content_fail=0
for new in "$DIST_DIR"/litertlm-*.tar.gz; do
  [[ -e "$new" ]] || continue
  base="$(basename "$new")"; plat="${base#litertlm-}"; plat="${plat%.tar.gz}"
  files="$(tar -tzf "$new" | sed 's|^\./||' | grep -vE '/$' | grep -vE '^\.?$' | sort -u)"
  for rule in "${FORBIDDEN[@]}"; do
    [[ "${rule%%:*}" == "$plat" ]] || continue
    pat="${rule#*:}"
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      # $pat unquoted on purpose: it is a glob.
      if [[ "$(basename "$f")" == $pat ]]; then
        echo "  [FAIL] $plat — must not ship: $f"
        content_fail=1
      fi
    done <<< "$files"
  done
  for rule in "${REQUIRED[@]}"; do
    [[ "${rule%%:*}" == "$plat" ]] || continue
    if ! printf '%s\n' "$files" | grep -qxF "${rule#*:}"; then
      echo "  [FAIL] $plat — required file missing: ${rule#*:}"
      content_fail=1
    fi
  done
done
# gpu_artisan on Windows: Google's litert-lm.dll runs on the DirectX shader
# compiler this archive bundles, so it must be the copy Google ships beside
# it in the LiteRT-LM 0.20.1 Windows wheel
# (lib/src/runtime/gpu_artisan.dart gpuArtisanWindowsShaderCompiler; a test
# holds the two lists equal). A DXC bump moves both, after a GPU_ARTISAN run.
GPU_ARTISAN_DXC=(
  "dxil.dll:058f2f52a680c38b223a5615b7df969def21f77e577562e5099d971dede992de"
  "dxcompiler.dll:b86a738ece4c05dbe2d9bbb29668a2ccb28a0740773c9b027cdc61e8d07b4d75"
)
for new in "$DIST_DIR"/litertlm-windows_x86_64.tar.gz; do
  [[ -e "$new" ]] || continue
  for pin in "${GPU_ARTISAN_DXC[@]}"; do
    name="${pin%%:*}"; want="${pin#*:}"
    # The member as tar lists it (with or without a leading ./).
    entry="$(tar -tzf "$new" | grep -E "^(\./)?${name//./\\.}\$" | head -1)"
    [[ -n "$entry" ]] || continue  # its absence fails REQUIRED above
    got="$(tar -xzOf "$new" "$entry" | shasum -a 256 | awk '{ print $1 }')"
    if [[ "$got" != "$want" ]]; then
      echo "  [FAIL] windows_x86_64 — $name is $got, not the copy gpu_artisan runs on ($want)"
      content_fail=1
    fi
  done
done
# No macOS companion is left for a SwiftPM zip (native-v0.20.0): not the
# Metal accelerator (decision D1), not the constraint provider (LLGuidance).
# Up to native-v0.19.1 the release carried both as xcframework zips beside a
# checksums_spm_macos.txt; none of them may come back.
for f in "$DIST_DIR"/*; do
  [[ -e "$f" ]] || continue
  case "$(basename "$f")" in
    *LiteRtLmMetalAccelerator*|*GemmaModelConstraintProvider*|checksums_spm_macos.txt)
      echo "  [FAIL] release asset must not ship (no macOS companion from native-v0.20.0): $(basename "$f")"
      content_fail=1 ;;
  esac
done
if [[ $content_fail -eq 1 ]]; then
  fail=1
else
  echo "  [ok]   no forbidden file shipped, every required file present"
fi

# Page alignment. The manifest check above answers "is every file still here";
# it cannot see that a file arrived misaligned. Google Play rejects an APK in
# which any .so has a PT_LOAD p_align below 16 KB, and the Qualcomm Skel blobs
# ship from the QAIRT SDK at 0x1000 — so this slipped through every build,
# every test and the manifest gate, and surfaced as a store rejection in a
# consumer's app (#529). Look inside the archives, not just at their listings.
echo
echo "==> Checking 16 KB page alignment inside each tarball"
align_tmp="$(mktemp -d)"   # cleaned by the single EXIT trap above
align_fail=0
for new in "$DIST_DIR"/litertlm-*.tar.gz; do
  [[ -e "$new" ]] || continue
  name="$(basename "$new")"
  # The NVIDIA assets hold two libraries for an opt-in stack, no
  # libLiteRtLm; they have a section of their own below, and the checks
  # that walk "$align_tmp"/litertlm-* expect a base archive.
  case "$name" in litertlm-nvidia-*) continue ;; esac
  dest="$align_tmp/${name%.tar.gz}"
  mkdir -p "$dest"
  tar -xzf "$new" -C "$dest"
  enforce=0
  case "$name" in litertlm-android_*) enforce=1 ;; esac
  if ! python3 - "$dest" "$name" "$enforce" <<'PYALIGN'
import glob, os, struct, sys

ALIGN = 0x4000
root, name, enforce = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
bad, checked = [], 0
for path in sorted(glob.glob(os.path.join(root, "**", "*.so"), recursive=True)
                   + glob.glob(os.path.join(root, "**", "*.dylib"), recursive=True)):
    data = open(path, "rb").read()
    if data[:4] != b"\x7fELF":
        continue                      # Mach-O / PE are not page-gated by Play
    if data[4] == 2:
        phoff = struct.unpack_from("<Q", data, 0x20)[0]
        phentsize, phnum = struct.unpack_from("<HH", data, 0x36)
        o_al, word = 0x30, "<Q"
    else:
        phoff = struct.unpack_from("<I", data, 0x1C)[0]
        phentsize, phnum = struct.unpack_from("<HH", data, 0x2A)
        o_al, word = 0x1C, "<I"
    aligns = [struct.unpack_from(word, data, phoff + i * phentsize + o_al)[0]
              for i in range(phnum)
              if struct.unpack_from("<I", data, phoff + i * phentsize)[0] == 1]
    if not aligns:
        continue
    checked += 1
    if min(aligns) < ALIGN:
        bad.append((os.path.basename(path), hex(min(aligns))))
if bad and enforce:
    print(f"  [FAIL] {name} — {len(bad)} of {checked} ELF object(s) below 16 KB:")
    for n, a in bad:
        print(f"         {n}  p_align={a}")
    sys.exit(1)
if bad:
    # Not Android, so Play never sees it: an x86_64 linker defaults p_align to
    # the 4 KB page it targets, and that is correct there. Printed, not failed.
    print(f"  [info] {name} — {len(bad)} of {checked} ELF object(s) below 16 KB "
          f"(not an APK payload, so not gated)")
elif checked == 0 and enforce:
    # The one bundle this gate exists for, with nothing in it to gate. That is a
    # broken archive or a wrong path, never a pass — "inspected nothing" and
    # "found nothing wrong" must not share an exit code.
    print(f"  [FAIL] {name} — no ELF objects found at all; the archive or the "
          f"path is wrong, so nothing was verified")
    sys.exit(1)
elif checked == 0:
    print(f"  [info] {name} — no ELF objects (Mach-O or PE bundle), nothing to check")
else:
    print(f"  [ok]   {name} — {checked} ELF object(s), all 16 KB-aligned")
PYALIGN
  then
    align_fail=1
  fi
done
if [[ $align_fail -eq 1 ]]; then
  echo
  echo "❌ ALIGNMENT CHECK FAILED — Google Play will reject any app shipping this."
  echo "   Relink the offending library with -Wl,-z,max-page-size=16384. (The"
  echo "   Qualcomm Skels no longer ship here: the hook raises their p_align.)"
  exit 1
fi

# The alignment scan above extracted every tarball into $align_tmp; check the
# Android one's imports there, on the bytes that will actually ship.
echo
echo "==> Checking every Android import is reachable through its own NEEDED"
for d in "$align_tmp"/litertlm-android_*; do
  [[ -d "$d" ]] || continue
  if ! python3 "$(dirname "$0")/check_android_needed.py" "$d"; then
    echo
    echo "❌ NEEDED CHECK FAILED — a library imports a symbol its NEEDED chain"
    echo "   cannot reach. A WEAK one binds to NULL and crashes on first call (#545)."
    exit 1
  fi
done

# Android's libLiteRtLm.so must link the OpenCL-only GPU accelerator
# (patch_c_api.sh section 19, decision D2): its name "GPU OpenCL", never the
# OpenCL + OpenGL one ("LiteRT GPU", which switches to OpenGL silently when
# OpenCL does not load). Read from the bytes, as build_android.sh does.
for d in "$align_tmp"/litertlm-android_*; do
  [[ -d "$d" ]] || continue
  lib="$d/libLiteRtLm.so"
  if [[ ! -s "$lib" ]]; then
    echo "  FAIL: $lib is missing or empty: the OpenCL-only check has nothing to read"
    fail=1
    continue
  fi
  if ! python3 - "$lib" <<'PYANDROIDGPU'
import sys
data = open(sys.argv[1], "rb").read()
cl = b"\0GPU OpenCL\0" in data
clgl = b"\0LiteRT GPU\0" in data or b"Using OpenGL instead" in data
if not cl or clgl:
    print(f"  FAIL: {sys.argv[1]}: GPU accelerator is not the OpenCL-only one "
          f"(GPU OpenCL: {cl}, OpenCL+OpenGL markers: {clgl})")
    sys.exit(1)
print(f"  ok: {sys.argv[1]}: OpenCL-only GPU accelerator")
PYANDROIDGPU
  then
    fail=1
  fi
done

echo
echo "==> Checking the Linux LiteRT runtime and accelerator are this build's"
# From native-v0.20.0 both are built by the Linux jobs from LiteRT's source,
# with clang-17 against Ubuntu 22.04's libstdc++, so each NEEDs
# libstdc++.so.6. Google's prebuilts of them (up to native-v0.19.1-c) linked
# their own libc++ and NEEDed only libc/libm/libdl/libpthread/librt: one of
# those in the archive means a stale prebuilt/ shipped instead of the build.
# The full link-closure and symbol check runs in the workflow
# (check_linux_bundle.py), where the build's own system libraries are.
for d in "$align_tmp"/litertlm-linux_*; do
  [[ -d "$d" ]] || continue
  if ! python3 - "$d" "$(basename "$d")" <<'PYLINUX'
import os, struct, sys

def needed(path):
    d = open(path, "rb").read()
    if d[:4] != b"\x7fELF" or d[4] != 2 or d[5] != 1:
        raise ValueError("not a 64-bit little-endian ELF")
    phoff, = struct.unpack_from("<Q", d, 0x20)
    phentsize, phnum = struct.unpack_from("<HH", d, 0x36)
    loads, dyn = [], None
    for i in range(phnum):
        p = phoff + i * phentsize
        typ, = struct.unpack_from("<I", d, p)
        off, vaddr, _, filesz = struct.unpack_from("<QQQQ", d, p + 8)
        if typ == 1:
            loads.append((vaddr, off, filesz))
        elif typ == 2:
            dyn = (off, filesz)
    if dyn is None:
        raise ValueError("no PT_DYNAMIC")
    entries, strtab = [], None
    for o in range(dyn[0], dyn[0] + dyn[1], 16):
        tag, val = struct.unpack_from("<qQ", d, o)
        if tag == 0:
            break
        if tag == 5:
            strtab = val
        entries.append((tag, val))
    if strtab is None:
        raise ValueError("no DT_STRTAB")
    for vaddr, off, filesz in loads:
        if vaddr <= strtab < vaddr + filesz:
            base = off + strtab - vaddr
            break
    else:
        raise ValueError("DT_STRTAB in no PT_LOAD")
    def s(o):
        return d[base + o:d.index(b"\0", base + o)].decode()
    return [s(v) for t, v in entries if t == 1]

root, label = sys.argv[1], sys.argv[2]
bad = False
for name in ("libLiteRt.so", "libLiteRtWebGpuAccelerator.so"):
    path = os.path.join(root, name)
    if not os.path.exists(path):
        print(f"  [FAIL] {label} — {name} is missing")
        bad = True
        continue
    try:
        got = needed(path)
    except (ValueError, struct.error, IndexError) as e:
        print(f"  [FAIL] {label} — cannot read the NEEDED entries of {name}: {e}")
        bad = True
        continue
    if "libstdc++.so.6" not in got:
        print(f"  [FAIL] {label} — {name} NEEDs {got}: no libstdc++.so.6, so it is "
              f"not this build (Google's prebuilt?)")
        bad = True
    else:
        print(f"  [ok]   {label} — {name} is this build (NEEDs {', '.join(got)})")
sys.exit(1 if bad else 0)
PYLINUX
  then
    echo
    echo "❌ LINUX RUNTIME CHECK FAILED — the archive does not carry the LiteRT"
    echo "   runtime and accelerator the workflow built from source."
    exit 1
  fi
done

echo
echo "==> Checking the NVIDIA assets against their base archives"
# check_nvidia_archive.py: the dispatch exports every LiteRtDispatchNvidia*
# function the same release's libLiteRtLm looks up by name (the dispatch has
# no version symbol: one from another LiteRT revision degrades to host
# sampling without a word), the compiler plugin its entry point, and on Linux
# neither carries a DT_RPATH/RUNPATH (CI leaves Bazel's _solib paths in).
nvidia_fail=0
nvidia_seen=0
for new in "$DIST_DIR"/litertlm-nvidia-*.tar.gz; do
  [[ -e "$new" ]] || continue
  nvidia_seen=1
  plat="$(basename "$new")"; plat="${plat#litertlm-nvidia-}"; plat="${plat%.tar.gz}"
  dest="$align_tmp/nvidia-$plat"
  mkdir -p "$dest"
  tar -xzf "$new" -C "$dest"
  if [[ ! -d "$align_tmp/litertlm-$plat" ]]; then
    echo "  [FAIL] nvidia-$plat — litertlm-$plat.tar.gz is not in $DIST_DIR;"
    echo "         the NVIDIA asset is checked against that release's libLiteRtLm."
    nvidia_fail=1
    continue
  fi
  if ! python3 "$(dirname "$0")/check_nvidia_archive.py" "$dest" \
        "$align_tmp/litertlm-$plat" "$plat"; then
    nvidia_fail=1
  fi
done
# Every release from native-v0.21.0-dev.20261205-a carries both: the hook
# pins one per target (nvidiaLiteRtArchives), and a missing asset fails every
# nvidia_npu build of that target at download.
for plat in linux_x86_64 windows_x86_64; do
  if [[ ! -e "$DIST_DIR/litertlm-nvidia-$plat.tar.gz" ]]; then
    echo "  [FAIL] litertlm-nvidia-$plat.tar.gz is not in $DIST_DIR — the hook"
    echo "         pins it for nvidia_npu builds of $plat."
    nvidia_fail=1
  fi
done
if [[ $nvidia_fail -eq 1 ]]; then
  echo
  echo "❌ NVIDIA ASSET CHECK FAILED — the [FAIL] lines above say what."
  exit 1
fi

echo
echo "==> Checking every bundle exports the C functions the Dart code binds"
# check_embedding_exports.py holds each bundle to the functions the code looks
# up, and a VM test keeps every list equal to the code: out of libLiteRtLm the
# EmbeddingGemma 2 pass (EmbeddingEngine, ModelInfo, error reporter, R5 §4.11),
# option scoring, the thinking token budget and the own-build symbol; out of
# the library LiteRtBindings opens (libLiteRtLm on Apple and Android,
# libLiteRt.so on Linux, LiteRt.dll on Windows) every LiteRT C function it
# looks up, among them the speech-to-text GPU options (#747). A rebuild that
# drops one ships a feature that fails at load on that platform alone.
emb_fail=0
for d in "$align_tmp"/litertlm-*; do
  [[ -d "$d" ]] || continue
  if ! python3 "$(dirname "$0")/check_embedding_exports.py" "$d" "$(basename "$d")"; then
    emb_fail=1
  fi
done
if [[ $emb_fail -eq 1 ]]; then
  echo
  echo "❌ EXPORTS CHECK FAILED — a function the Dart code binds is missing on that"
  echo "   platform (the [FAIL] lines above name it and the library). Export it"
  echo "   (libLiteRtLm on Windows: LITERT_LM_C_API_EXPORT or a .def entry; the"
  echo "   LiteRT C functions come from libLiteRt.so / LiteRt.dll, which the Linux"
  echo "   and Windows workflows build from LiteRT's source from v0.20.0) and rebuild."
  exit 1
fi

echo
echo "==> Checking every libLiteRtLm exports the stopped-turn rewind"
# patch_c_api.sh section 16. A library without it still answers after a stop:
# RecoveringConversationHandle rebuilds the conversation from text instead,
# so that platform alone would silently lose earlier images and audio.
rewind_fail=0
for d in "$align_tmp"/litertlm-*; do
  [[ -d "$d" ]] || continue
  if ! python3 - "$(dirname "$0")" "$d" "$(basename "$d")" <<'PYEOF_REWIND'
import os
import struct
import sys
sys.path.insert(0, sys.argv[1])
from check_embedding_exports import FormatError, exports, find_main_library
symbol = "litert_lm_conversation_rewind_cancelled_turn"
label = sys.argv[3]
libraries = find_main_library(sys.argv[2])
if len(libraries) != 1:
    print(f"  [FAIL] {label} — expected one main library, found {libraries}")
    sys.exit(1)
library = libraries[0]
shown = os.path.relpath(library, sys.argv[2])
try:
    names = exports(library)
except (FormatError, struct.error, ValueError, IndexError) as e:
    print(f"  [FAIL] {label} — cannot read the exports of {shown}: {e}")
    sys.exit(1)
if symbol not in names:
    print(f"  [FAIL] {label} — {shown} does not export {symbol}")
    sys.exit(1)
# The symbol kept its name when its contract changed (three arguments, then
# five), so the name alone cannot tell the builds apart; this message exists
# only in the current one.
contract = b"The last turn failed; the conversation cannot continue."
with open(library, "rb") as f:
    if contract not in f.read():
        print(f"  [FAIL] {label} — {shown} exports {symbol} from an older "
              f"build of the patch")
        sys.exit(1)
print(f"  [ok]   {label} — {shown} exports {symbol} (current contract)")
PYEOF_REWIND
  then
    rewind_fail=1
  fi
done
if [[ $rewind_fail -eq 1 ]]; then
  echo
  echo "❌ REWIND EXPORT CHECK FAILED — patch_c_api.sh section 16 did not reach"
  echo "   that library. Rebuild it from a patched tree."
  exit 1
fi

echo
echo "==> Checking section 34 (OpenCL work groups) is in Android alone"
# patch_c_api.sh section 34 is built into Android's libLiteRtLm (its delegate
# check, the |wgcheck2 program-cache suffix and the create retry) and into
# nothing else: the check is OpenCL's, and on another platform the same
# delegate code would only add a suffix nothing needs. The markers are strings
# only that code holds.
# Every file of a non-Android archive is read: there the delegate can live in
# libLiteRt or an accelerator library, not in libLiteRtLm.
wg_fail=0
for d in "$align_tmp"/litertlm-*; do
  [[ -d "$d" ]] || continue
  if ! python3 - "$(dirname "$0")" "$d" "$(basename "$d")" <<'PYEOF_WG'
import os
import sys
sys.path.insert(0, sys.argv[1])
from check_embedding_exports import find_main_library
root, label = sys.argv[2], sys.argv[3]
markers = (b"|wgcheck2", b"Creating the engine again", b"Creating it again (attempt")
if label.startswith("litertlm-android_"):
    libraries = find_main_library(root)
    if len(libraries) != 1:
        print(f"  [FAIL] {label} — expected one main library, found {libraries}")
        sys.exit(1)
    data = open(libraries[0], "rb").read()
    missing = [m.decode() for m in markers if m not in data]
    if missing:
        print(f"  [FAIL] {label} — {os.path.relpath(libraries[0], root)} lacks "
              f"section 34 ({', '.join(missing)})")
        sys.exit(1)
    print(f"  [ok]   {label} — section 34 compiled in")
    sys.exit(0)
carriers = []
for folder, _, files in os.walk(root):
    for name in files:
        path = os.path.join(folder, name)
        if os.path.islink(path):
            continue
        data = open(path, "rb").read()
        if any(m in data for m in markers):
            carriers.append(os.path.relpath(path, root))
if carriers:
    print(f"  [FAIL] {label} — section 34 is Android-only, but "
          f"{', '.join(sorted(carriers))} carry it")
    sys.exit(1)
print(f"  [ok]   {label} — no section 34 (Android-only)")
PYEOF_WG
  then
    wg_fail=1
  fi
done
if [[ $wg_fail -eq 1 ]]; then
  echo
  echo "❌ SECTION 34 CHECK FAILED — Android must carry it and nothing else may."
  echo "   build_android.sh sets LITERTLM_KERNEL_WG_PATCH=1; no other build does."
  exit 1
fi

echo
echo "==> Checking section 42 (CPU context switch moves the state) in every libLiteRtLm"
# patch_c_api.sh section 42 adds no export, so a libLiteRtLm built without it
# (a stale prebuilt/, an older build in the cache) would pass every export
# check above. The markers are messages only the section's code holds: the
# executor's refusal of a context without its state, and ResourceManager's
# check before a switch.
switch_fail=0
for d in "$align_tmp"/litertlm-*; do
  [[ -d "$d" ]] || continue
  if ! python3 - "$(dirname "$0")" "$d" "$(basename "$d")" <<'PYEOF_SWITCH'
import os
import sys
sys.path.insert(0, sys.argv[1])
from check_embedding_exports import find_main_library
root, label = sys.argv[2], sys.argv[3]
markers = (b"Cannot switch to a context past step 0 that holds no state.",
           b"refusing to switch away from it.")
libraries = find_main_library(root)
if len(libraries) != 1:
    print(f"  [FAIL] {label} — expected one main library, found {libraries}")
    sys.exit(1)
data = open(libraries[0], "rb").read()
missing = [m.decode() for m in markers if m not in data]
if missing:
    print(f"  [FAIL] {label} — {os.path.relpath(libraries[0], root)} lacks "
          f"section 42 ({', '.join(missing)})")
    sys.exit(1)
print(f"  [ok]   {label} — section 42 compiled in")
PYEOF_SWITCH
  then
    switch_fail=1
  fi
done
if [[ $switch_fail -eq 1 ]]; then
  echo
  echo "❌ SECTION 42 CHECK FAILED — rebuild that libLiteRtLm from a patched tree."
  exit 1
fi

echo
echo "==> Checking section 38 (the computed GPU cache label) in every delegate binary"
# patches/litert_gpu_cache_build_label.patch keys the GPU program cache and the
# weight cache by the build (program_cache_label.py: the pins and a hash over
# the patches that change generated code). The label is computed here again
# from the same file patch_c_api.sh wrote it from, so a stale label, a binary
# from another build or a delegate binary without the patch fails. Every
# binary that holds the ML Drift delegate must carry it twice (program cache,
# weight cache): libLiteRtLm on Android, iOS and macOS, the WebGPU accelerator
# on Linux and Windows (both of Windows' names).
if ! python3 - "$(dirname "$0")" "$align_tmp" <<'PYEOF_LABEL'
import glob
import os
import sys
sys.path.insert(0, sys.argv[1])
from check_embedding_exports import find_main_library
from program_cache_label import label
checked = 0
failed = False
for root in sorted(glob.glob(os.path.join(sys.argv[2], "litertlm-*"))):
    if not os.path.isdir(root):
        continue
    name = os.path.basename(root)
    expected = label(name.startswith("litertlm-android_")).encode()
    if name.startswith(("litertlm-android_", "litertlm-ios_", "litertlm-macos_")):
        binaries = find_main_library(root)
        if len(binaries) != 1:
            print(f"  [FAIL] {name} — expected one libLiteRtLm, found {binaries}")
            failed = True
            continue
    elif name.startswith("litertlm-linux_"):
        binaries = [os.path.join(root, "libLiteRtWebGpuAccelerator.so")]
    elif name.startswith("litertlm-windows_"):
        binaries = [os.path.join(root, "LiteRtWebGpuAccelerator.dll"),
                    os.path.join(root, "libLiteRtWebGpuAccelerator.dll")]
    else:
        print(f"  [FAIL] {name} — no rule for which binary holds the delegate")
        failed = True
        continue
    for path in binaries:
        if not os.path.isfile(path):
            print(f"  [FAIL] {name} — {os.path.basename(path)} is missing")
            failed = True
            continue
        count = open(path, "rb").read().count(expected)
        if count < 2:
            print(f"  [FAIL] {name} — {os.path.basename(path)} carries the label "
                  f"{expected.decode()} {count} time(s), expected 2 (program and weight cache)")
            failed = True
            continue
    checked += 1
    if not failed:
        print(f"  [ok]   {name} — {expected.decode()} in "
              f"{', '.join(os.path.basename(p) for p in binaries)}")
if checked == 0:
    print("  [FAIL] no archive was checked")
    failed = True
print(f"  {checked} archive(s) checked")
sys.exit(1 if failed else 0)
PYEOF_LABEL
then
  echo
  echo "❌ SECTION 38 CHECK FAILED — every delegate binary must carry this build's GPU cache label."
  exit 1
fi

echo
echo "==> Checking the Windows C++ runtime against what the docs promise"
# The docs tell Windows end-users what they must install. That sentence is a
# claim about the bundle's import tables, and it drifted for a year: the pages
# asked for "Visual C++ Redistributable 2019 or newer" while `LiteRtLm.dll` also
# needed `vcruntime140_threads.dll`, which VS 2022 17.8 introduced and the 2019
# redistributable does not carry. Nothing failed until a Microsoft Store
# certification VM refused the app (#456).
#
# Since litertlm 1.7.1 the runtime is linked statically and the promise is
# "nothing to install". This checks that promise against the bytes, here rather
# than in a separate tool, because here is where the bundle changes: an Intel
# OpenVINO bump is exactly how a ninth CRT-importing DLL — or `_threads` coming
# back — would arrive, and the page saying "nothing to install" would go on
# saying it.
win_dir=""
for d in "$align_tmp"/litertlm-windows_*; do
  [[ -d "$d" ]] && win_dir="$d"
done
if [[ -z "$win_dir" ]]; then
  # Reachable only for a release that ships no Windows tarball at all. A
  # release that DROPPED one has already failed the manifest stage above, which
  # is where "was an asset of the previous tag but was not packed" is caught.
  echo "  [skip] this release ships no Windows tarball"
else
  # `dirname $0` does not resolve a symlink, and this script is short enough to
  # be symlinked somewhere convenient. Resolve before walking up.
  self="$0"
  while [[ -L "$self" ]]; do
    link="$(readlink "$self")"
    case "$link" in /*) self="$link" ;; *) self="$(dirname "$self")/$link" ;; esac
  done
  REPO_ROOT="$(cd "$(dirname "$self")/../../../.." && pwd)"
  # `if ! cmd` rather than `cmd; if [[ $? -ne 0 ]]`: under `set -e` the second
  # form never reaches the test — bash exits at the failing command and the
  # explanatory banner is dead code. Measured on bash 3.2.
  if ! WIN_DIR="$win_dir" REPO_ROOT="$REPO_ROOT" python3 - <<'PYWIN'
import glob, io, os, re, struct, sys

win, root = os.environ["WIN_DIR"], os.environ["REPO_ROOT"]

def pe_imports(path):
    """DLL names from the PE import directory.

    Every malformed shape raises. A parser that returns an empty list for input
    it did not understand reports "imports no C++ runtime", which is the answer
    this whole check exists to distrust. Directory index 1 — index 0 is the
    export table, and a first version read that and returned plausible nonsense.
    """
    d = open(path, "rb").read()
    if d[:2] != b"MZ":
        raise ValueError("not a PE file (no MZ)")
    if len(d) < 0x40:
        raise ValueError("truncated DOS header")
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    if pe + 24 > len(d) or d[pe:pe + 4] != b"PE\0\0":
        raise ValueError("no PE signature")
    nsec, = struct.unpack_from("<H", d, pe + 6)
    sizeopt, = struct.unpack_from("<H", d, pe + 20)
    opt = pe + 24
    magic, = struct.unpack_from("<H", d, opt)
    if magic not in (0x10B, 0x20B):
        raise ValueError("unknown optional-header magic 0x%x" % magic)
    ddbase = opt + (112 if magic == 0x20B else 96)
    nrva, = struct.unpack_from("<I", d, ddbase - 4)
    if nrva < 2:
        raise ValueError("no import data directory")
    imp_rva, imp_size = struct.unpack_from("<II", d, ddbase + 8)
    if not imp_rva:
        return []
    secs = []
    for i in range(nsec):
        h = opt + sizeopt + i * 40
        if h + 40 > len(d):
            raise ValueError("truncated section table")
        vs, va, rs, ra = struct.unpack_from("<IIII", d, h + 8)
        secs.append((va, vs, rs, ra))
    def off(rva):
        # Bounded by SizeOfRawData, not by max(VirtualSize, SizeOfRawData): the
        # virtual tail of a section is zero-filled and has no bytes in the file,
        # so mapping it would read whatever follows and call it a name.
        for va, vs, rs, ra in secs:
            if va <= rva < va + vs:
                delta = rva - va
                if delta >= rs:
                    raise ValueError("RVA 0x%x is in a section's virtual tail" % rva)
                fo = ra + delta
                if fo >= len(d):
                    raise ValueError("RVA 0x%x maps past end of file" % rva)
                return fo
        raise ValueError("RVA 0x%x is in no section" % rva)
    out, o, limit = [], off(imp_rva), None
    if imp_size:
        limit = o + imp_size
    while True:
        if limit is not None and o + 20 > limit:
            break
        if o + 20 > len(d):
            raise ValueError("import descriptor runs past end of file")
        ent = d[o:o + 20]
        if ent == b"\0" * 20:
            break
        nr, = struct.unpack_from("<I", ent, 12)
        if nr:
            no = off(nr)
            z = d.find(b"\0", no)
            if z < 0:
                raise ValueError("unterminated import name")
            out.append(d[no:z].decode("ascii", "replace"))
        o += 20
    return out

CRT = re.compile(r"^(msvcp|vcruntime|concrt)\d", re.I)
# What a Flutter Windows app resolves anyway. NOT what the redistributable
# installs — the redist also carries vcruntime140_threads.dll, and needing that
# one is exactly #456.
ALLOWED = {"msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll"}

# Recursive: "*.dll" would describe the flat bundle we ship today and quietly
# stop describing it the day anything lands in a subdirectory.
dlls = sorted(glob.glob(os.path.join(win, "**", "*.dll"), recursive=True))
if not dlls:
    sys.exit("  [FAIL] the Windows tarball contains no DLLs — nothing was checked")

crt, dispatch_importers, fail = {}, [], False
for path in dlls:
    name = os.path.relpath(path, win)
    try:
        imp = pe_imports(path)
    except Exception as e:
        print(f"  [FAIL] {name}: {e}")
        fail = True
        continue
    got = sorted({i for i in imp if CRT.match(i)}, key=str.lower)
    if got:
        crt[name] = got
    if any(i.lower() == "litertdispatch.dll" for i in imp):
        dispatch_importers.append(name)

clean = len(dlls) - len(crt)
print(f"    {len(dlls)} DLL(s): {clean} import no C++ runtime, {len(crt)} do")

# 1. The libraries we build must carry their own runtime: LiteRtLm.dll, and
#    from v0.20.0 libLiteRt.dll (and its LiteRt.dll copy) and the WebGPU
#    accelerator (both its names), built from LiteRT's source /MT
#    (patches/litert_libLiteRt_static_crt.patch, D9). Windows filenames are
#    case-insensitive, so match that way.
STATIC = {"litertlm.dll", "liblitert.dll", "litert.dll",
          "liblitertwebgpuaccelerator.dll", "litertwebgpuaccelerator.dll"}
for n in sorted(crt):
    if os.path.basename(n).lower() in STATIC:
        print(f"  [FAIL] {n} imports {', '.join(crt[n])} —"
              " static_link_msvcrt did not apply")
        fail = True
if not any(os.path.basename(p).lower() == "litertlm.dll" for p in dlls):
    print("  [FAIL] no LiteRtLm.dll in the Windows tarball — the assertion about"
          " it cannot have been checked")
    fail = True

# 2. Nothing may need a runtime a Flutter app does not already resolve. Stated
#    as a property: naming vcruntime140_threads.dll would catch only the one
#    spelling that has already bitten us.
for name, got in sorted(crt.items()):
    bad = [g for g in got if g.lower() not in ALLOWED]
    if bad:
        print(f"  [FAIL] {name} needs {', '.join(bad)}, which an end-user would"
              " have to install")
        fail = True

# 3. The NPU stack is reachable only through PreferredBackend.npu. A static
#    import from an always-loaded DLL would make that false, and the docs say it.
if dispatch_importers:
    print("  [FAIL] these statically import LiteRtDispatch.dll, so its OpenVINO"
          f" runtime loads unconditionally: {', '.join(dispatch_importers)}")
    fail = True

# 4. Every page that states the split must state the measured one, and each of
#    them must still state it — one page keeping the sentence would otherwise
#    cover for three that dropped it.
# The core README left this list when it became a landing page (4ed9da27): it
# makes no runtime promise any more. If it ever does again, it goes back here.
DOCS = ["website/content/docs/desktop.md",
        "packages/flutter_edge_ai/DESKTOP_SUPPORT.md",
        "packages/flutter_edge_ai/skills/flutter-edge-ai-inference/references/platform-setup.md"]
COUNT = re.compile(r"(\d+) of (?:the bundle's |its )?(\d+) DLLs")
# Every mention of a redistributable must be a denial or a description of the
# past. Checking for instruction verbs instead would miss "Download the …" and
# any phrasing nobody thought of; this way an approving mention has to opt in.
# Deliberately narrow. "before" and "was" were in a first draft and would have
# waved through "Download the Visual C++ Redistributable before launching."
DENIAL = re.compile(r"\bno\b|\bnot\b|\bnothing\b|\bnever\b|\blacks\b|\babsent\b|"
                    r"\bused to\b|\bup to\b|\bpreviously\b|\b1\.7\.0\b", re.I)
for rel in DOCS:
    p = os.path.join(root, rel)
    if not os.path.exists(p):
        print(f"  [FAIL] {rel} is gone — this check names the pages it guards")
        fail = True
        continue
    text = io.open(p, encoding="utf-8").read()
    hits = list(COUNT.finditer(text))
    if not hits:
        print(f"  [FAIL] {rel} no longer states the DLL split; this check would"
              " pass vacuously for it")
        fail = True
    for m in hits:
        if (int(m.group(1)), int(m.group(2))) != (clean, len(dlls)):
            line = text[:m.start()].count("\n") + 1
            print(f'  [FAIL] {rel}:{line} says "{m.group(0)}";'
                  f" measured {clean} of {len(dlls)}")
            fail = True
    for sentence in re.split(r"(?<=[.!?])\s+|\n\n", text):
        if not re.search(r"redistributable", sentence, re.I):
            continue
        if DENIAL.search(sentence):
            continue
        line = text[:text.index(sentence)].count("\n") + 1
        one = " ".join(sentence.split())[:80]
        print(f'  [FAIL] {rel}:{line} mentions a redistributable without denying'
              f' it is needed: "{one}"')
        fail = True

if fail:
    sys.exit(1)
print(f"    docs agree: {clean} of {len(dlls)}, nothing to install")
PYWIN
  then
    echo
    echo "❌ WINDOWS RUNTIME CHECK FAILED — the bundle and the docs disagree, or"
    echo "   a DLL now needs a runtime the end-user would have to install."
    echo "   Fix whichever is wrong before publishing; #456 is what happens when"
    echo "   the page keeps promising something the bytes stopped doing."
    exit 1
  fi
fi

echo
if [[ $checked -eq 0 ]]; then
  echo "❌ MANIFEST CHECK DID NOT RUN — zero platforms compared."
  echo "   $skipped tarball(s) had no counterpart in $PREV_TAG."
  echo "   A check that compared nothing is not a check that passed; if every"
  echo "   platform really is new, you are comparing against the wrong tag."
  exit 1
fi

if [[ $fail -eq 1 ]]; then
  echo "❌ MANIFEST CHECK FAILED — files disappeared vs $PREV_TAG."
  echo "   If a removal is intentional, add it to INTENTIONAL_DROPS with a reason."
  echo "   Otherwise a build step (e.g. build_qualcomm_dispatch.sh / Intel NPU"
  echo "   staging) did not run — rebuild before publishing."
  exit 1
fi

echo "✅ MANIFEST CHECK PASSED — $checked platform(s) compared against $PREV_TAG, no unexplained file drops."
if [[ $skipped -gt 0 ]]; then
  echo "   ($skipped tarball(s) skipped as new platforms.)"
fi
