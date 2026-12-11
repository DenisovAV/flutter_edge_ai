#!/usr/bin/env python3
"""The GPU cache label of a native build (patch_c_api.sh section 38).

    program_cache_label.py <android|other|pins>

Prints the label patches/litert_gpu_cache_build_label.patch puts into the
ML Drift delegate's program-cache key and weight-cache identifier: the build
that generated the kernels and converted the weights. patch_c_api.sh writes it
into the patch it queues; verify_tarball_manifest.sh computes it again and
requires it in every archive's delegate binaries. Nobody writes it by hand.

What it covers, and why each input is there:
  - the ML Drift, LiteRT and LiteRT-LM refs of the build (the pins below,
    which patch_c_api.sh holds equal to the tree it patches); the LiteRT-LM
    ref also stands for upstream's own litert and ml_drift patches
    (third_party/litert/litert.patch, the WGSL `active` rename;
    third_party/ml_drift/metal_buffer_limits.patch, v0.20.2, Metal binding
    limits and Split's fan-out on every API) and the ml_drift patch_cmds;
  - a hash over our patches that change generated GPU code or converted
    weights: every ML Drift patch of that build, and the LiteRT ones that
    reach the delegate's code generation (Adreno flash-decode keys, the Intel
    no-dp4a guard, sections 39 and 40's graph building) — on Android also
    section 34's two delegate patches and section 43's ML Drift backport;
  - nothing else: patches that change loading, registration, the CRT or the
    C API (gpu_registry_apple, libLiteRt_static_crt,
    compiled_model_work_group_retry, the LiteRT-LM patches)
    do not change what a cache entry holds.
A change to any input changes the label, and an app upgraded across it
rebuilds its GPU caches once. Change this list when a patch starts or stops
affecting generated code.
"""

import hashlib
import os
import sys

# The pins of the build. patch_c_api.sh fails when the tree it patches differs.
ML_DRIFT_COMMIT = "1b18771f44c0be3d972847b31a80f6dc3d6964b5"
LITERT_REF = "28e1e805d5abc7ecd1951f8cf0fbde739cd6f709"
LITERTLM_REF = "5a1cfa11ddc9c46c81a9641224ab4204c1ae8f83"

# Our patches that change generated code or converted weights.
CODEGEN_PATCHES = [
    "ml_drift_backports_e9229fa8.patch",
    "ml_drift_verifier_table_limit.patch",
    "litert_adreno_flash_decode_keys.patch",
    "litert_intel_webgpu_no_dp4a.patch",
    "litert_fully_connected_output_reshape.patch",
    "litert_elementwise_constant_rank_reshape.patch",
]
# Android only: section 34's two patches and section 43's.
ANDROID_CODEGEN_PATCHES = [
    "ml_drift_kernel_work_group_limit.patch",
    "litert_kernel_work_group_cap.patch",
    "ml_drift_adreno_wave_memory_937dc5f.patch",
]


def label(android: bool) -> str:
    patches_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                               "patches")
    names = sorted(CODEGEN_PATCHES + (ANDROID_CODEGEN_PATCHES if android else []))
    digest = hashlib.sha256()
    for name in names:
        with open(os.path.join(patches_dir, name), "rb") as f:
            data = f.read()
        digest.update(name.encode() + b"\0" + str(len(data)).encode() + b"\0")
        digest.update(data)
    return "gpucache=%s.%s.%s.%s" % (ML_DRIFT_COMMIT[:8], LITERT_REF[:8],
                                     LITERTLM_REF[:8], digest.hexdigest()[:12])


def main() -> None:
    if len(sys.argv) != 2 or sys.argv[1] not in ("android", "other", "pins"):
        sys.exit(__doc__)
    if sys.argv[1] == "pins":
        # For patch_c_api.sh's check against the tree it patches.
        print(ML_DRIFT_COMMIT, LITERT_REF, LITERTLM_REF)
        return
    print(label(sys.argv[1] == "android"))


if __name__ == "__main__":
    main()
