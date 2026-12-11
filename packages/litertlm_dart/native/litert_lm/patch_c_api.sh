#!/bin/bash
# Patch LiteRT-LM C API source to add:
# 1. cc_binary(linkshared=True) target for shared library (Linux dynamic-list
#    + Windows .def whitelist for the symbols our Dart FFI bindings call)
# 2. setters for the four NPU executor flags (use_hw_masking_for_npu etc.)
# 3. GPU smooth-UI knobs — gpu_context_low_priority + kernel_batch_size (#364)
# 4. LiteRT patches: Apple registers only the statically linked GPU
#    accelerator; upstream's own litert patch (-p1 copy) and two LiteRT
#    backports after the pin
# 16. litert_lm_conversation_rewind_cancelled_turn: a stopped turn is rewound
#     instead of leaving the conversation poisoned
# 17. SentencePiece loads a BPE vocabulary with a NUL-byte piece (#659); on
#     v0.19.0 a second patch on top of upstream's, which accepts only "\0"
# 26. ThinkingBudgetConstraint copies a user bitmap by data() and vocabulary
#     size (up to native-v0.19.1 the bitmap came from Google's libc++ provider)
#
# 28. Apple: Metal argument buffers stay on (every run of this line is with them
#     on; upstream's off mode, fixed for Gemma 4 in v0.20.2, is not measured here)
# 29. Tool-call constraints from LLGuidance (every tool_choice), not FST
# 31. FunctionGemma: tool-call arguments in the declared order under LLGuidance
# 34. Android OpenCL: a work group that does not fit the compiled kernel fails
#     at engine create, and the create is retried with a lower limit
# 35. ML Drift: a serialized inference context is verified with a table limit
#     scaled to its size, so large graphs restore from the program cache
# 37. ML Drift: fixes between 1b18771f and e9229fa8 (v0.20.0's ML Drift), after
#     upstream's own ML Drift patch (v0.20.2, Metal binding limits)
# 38. GPU program and weight caches keyed by a computed build label (every platform)
# 39. ML Drift delegate: a FULLY_CONNECTED with int8 or int4 weights reshapes its
#     output like the float one (one helper for every weight kind; #922)
# 40. ML Drift delegate: a binary op of a runtime input and a constant runs in
#     right-aligned shapes when the input's layout differs from the constant's
#     or the output's (#923)
# 42. A CPU conversation switch moves the live KV cache / state to the outgoing
#     conversation instead of deep-copying it (#920, LiteRT-LM #4933)
#
# v0.20.2 migration (native-v0.20.2): the LiteRT, ML Drift, TensorFlow and
# XNNPACK pins are v0.20.1's. Section 30 is gone (upstream a9f059a hoists the
# directive out of the macro the same way); section 36 is gone (upstream's new
# ml_drift patch_cmd writes the same static_cast, and its grep fails the fetch
# when the line is already changed). Upstream now patches the ml_drift archive
# itself (metal_buffer_limits.patch, #4886, -p0), so its patch joins our -p1
# list first, as section 10b does for the litert archive. Section 38's label
# changes on every platform (the LiteRT-LM ref, and section 36 leaves its list).
#
# native-v0.20.1-b (built, never published; section 42 first ships in
# native-v0.20.2): section 42 (LiteRT-LM source, every platform). Section 41
# is native-v0.21.0's ML Drift WeightsDescription fix; the number is kept
# free here so the two lines do not name different patches alike.
#
# native-v0.20.1-a: sections 39 and 40 (two LiteRT patches queued by section
# 10b on every platform; both change generated GPU graphs, so section 38's
# label changes on every platform); section 34 also retries
# LiteRtCreateCompiledModel, the C API speech models load through (Android).
#
# v0.20.1 migration: the LiteRT pin 28e1e805 (v2.4.1) contains three of the
# 10b backports (aa9e40cd5, 435efa884, 4be73079f) and upstream's own litert
# patch joins the list; section 16 is rebased (rewinding stays off only on the
# NPU, where Dart rebuilds) and always waits before its checkpoint; ML Drift
# goes back to 1b18771f (LiteRT v2.4.1's) from v0.20.0's e9229fa8, so section
# 37 carries the fixes in between, 36 6f429d3's MSVC fix, and 34/35 are
# re-made on top; section 38 keys the GPU caches by a computed build label
# (Android's |wgcheck1 also became |wgcheck2 on the way); section 21's
# XNNPACK patch is re-made against d89ef666.
#
# v0.20.0 migration: sections 15, 22, 24 and 27 are anchors only now (upstream
# a48771d2, 9738e180, e0dcad4e and 3db1cfd0ab ship what they patched); section
# 10b drops the Google Tensor dispatch and Intel GlobalGraph v3 backports (in
# the LiteRT pin bf49eb62) and adds two LiteRT backports after that pin
# (aa9e40cd5, 95d3d567b). Section 12 (the Linux ABI bridge to Google's prebuilt
# Gemma constraint provider, #551) is deleted: with section 29 the Gemma data
# processors build their tool-call constraints with LLGuidance, the code it
# bridged is compiled out (LITERT_LM_USE_FST_TOOL_CALL_CONSTRAINTS unset), and
# no provider is linked or shipped. Section 13 (TFLiteWeights read by path on
# Linux and Windows) is deleted too: it kept a C++ map from crossing into
# Google's prebuilt libLiteRt, which no longer ships (both platforms build
# libLiteRt from source with the runtime's own standard library and, on
# Windows, CRT). A Linux x64 build without it gave bit-identical EmbeddingGemma
# 2 270m/440m/740m vectors on CPU and GPU (texts, images, audio) and passed
# Gemma 4 E2B text, images, audio, tools, thinking and stop-rewind on both
# (T4 VM, CI run 45664837300, 2026-11-26); Windows had compiled it out since
# decision D9. Its anchor checks went with it: they guarded the assumptions of
# the rewrite, and the in-memory weight map they kept out is safe to hand over
# to a libLiteRt of the same build.
#
# v0.17.0 migration: section 11 (minizip/zlib mirror) was deleted — upstream's
# WORKSPACE now ships `urls = [tensorflow mirror, mirror.bazel.build,
# zlib.net]`, which is exactly what that section existed to add. It had become
# a permanent WARN, and a patcher that always warns is one whose warnings
# nobody reads.
#
# v0.14.0 migration (Phase 0): upstream 80f301f natively added a per-session
# sampler C API, set_max_num_images, set_litert_dispatch_lib_dir, set_cache_dir
# propagation, and the no-arg create()+setter conversation-config pattern —
# this obsoleted the former sections 2/3/4/5/6/7/8/9 of this script (they
# duplicated/monkey-patched now-native functionality, and two of them targeted
# session_basic.cc internals upstream deleted). Removed at the bump; kept
# section numbers below are the surviving originals, not renumbered.
#
# Usage: patch_c_api.sh <litert_lm_dir>
# Example: patch_c_api.sh /tmp/LiteRT-LM

set -euo pipefail

DIR="${1:?Usage: patch_c_api.sh <litert_lm_dir>}"
# Section 34 switch: 1 only from build_android.sh, 0 (or unset) everywhere else.
case "${LITERTLM_KERNEL_WG_PATCH:-0}" in
  0|1) ;;
  *) echo "  ERROR: LITERTLM_KERNEL_WG_PATCH must be 0 or 1, not '$LITERTLM_KERNEL_WG_PATCH'" >&2; exit 1 ;;
esac

echo "Patching LiteRT-LM C API in $DIR..."

# ── 1. Add shared library target to c/BUILD ──
# On Linux, use --dynamic-list (Google's own pattern from
# runtime/engine/litert_lm_main.exported_symbols) to extend the dynamic
# export set with LiteRt*/litert_lm_* while keeping internal symbols
# visible — the WebGPU accelerator plugin needs to resolve LiteRt* C API
# via dlsym(RTLD_DEFAULT) during auto-registration.
#
# Requires building with --define=litert_runtime_link_mode=dynamic so that
# libLiteRtLm references libLiteRt dynamically at runtime instead of statically
# linking the LiteRt C API, which would put two copies of the runtime in the
# process alongside the prebuilt accelerator.
#
# NOT litert_link_capi_so=true. Upstream deleted that name; no config_setting
# reads it, and Bazel accepts unknown --defines silently, so passing it links
# statically while looking correct. That is what broke Windows GPU from
# v0.14.0 (when Dawn was split into its own library) through v0.16.0 — and was
# misreported upstream as LiteRT-LM #2957 before the cause turned out to be
# ours. The live name is documented in upstream's
# docs/getting-started/build-and-run.md as required for GPU. Its old companion,
# resolve_symbols_in_exec, was deleted in LiteRT fd031ae5 (the v0.18.0 pin).
if ! grep -q '"libLiteRtLm.dylib"' "$DIR/c/BUILD"; then
  # Dynamic-list: make these symbols visible in the dynamic export table.
  cat > "$DIR/c/dynamic_list.lds" << 'LDSEOF'
{
  LiteRt*;
  litert_lm_*;
};
LDSEOF

  # Windows .def: whitelist of symbols to export from LiteRtLm.dll.
  # Derived from lib/src/ffi/litert_lm_bindings.dart lookupFunction calls.
  # The EmbeddingEngine C API leaves the DLL through LITERT_LM_C_API_EXPORT;
  # the two response getters section 14 adds are also named here, so a tree
  # that lost section 14 fails the Windows link instead of shipping without.
  # The three stream-chunk accessors are named for the same reason: the Dart
  # client resolves them with GetProcAddress on this DLL and hands them to
  # stream_proxy_create_v1, which refuses to build a proxy without all three, so a
  # tree that stopped exporting them should fail the link, not ship a client that
  # throws on the first send. Section 16's rewind is named for the same reason.
  cat > "$DIR/c/windows_exports.def" << 'DEFEOF'
LIBRARY "LiteRtLm"
EXPORTS
  litert_lm_benchmark_info_delete
  litert_lm_benchmark_info_get_decode_token_count_at
  litert_lm_benchmark_info_get_decode_tokens_per_sec_at
  litert_lm_benchmark_info_get_num_decode_turns
  litert_lm_benchmark_info_get_num_prefill_turns
  litert_lm_benchmark_info_get_prefill_token_count_at
  litert_lm_benchmark_info_get_prefill_tokens_per_sec_at
  litert_lm_benchmark_info_get_time_to_first_token
  litert_lm_benchmark_info_get_total_init_time_in_second
  litert_lm_conversation_cancel_process
  litert_lm_conversation_config_create
  litert_lm_conversation_config_delete
  litert_lm_conversation_config_set_enable_constrained_decoding
  litert_lm_conversation_config_set_extra_context
  litert_lm_conversation_config_set_messages
  litert_lm_conversation_config_set_session_config
  litert_lm_conversation_config_set_system_message
  litert_lm_conversation_config_set_tools
  litert_lm_conversation_create
  litert_lm_conversation_delete
  litert_lm_conversation_get_benchmark_info
  litert_lm_conversation_get_last_turn_end
  litert_lm_conversation_rewind_cancelled_turn
  litert_lm_conversation_send_message
  litert_lm_conversation_send_message_stream
  litert_lm_embedding_response_get_input_length
  litert_lm_embedding_response_get_truncated_length
  litert_lm_engine_create
  litert_lm_engine_create_session
  litert_lm_engine_delete
  litert_lm_engine_settings_create
  litert_lm_engine_settings_delete
  litert_lm_engine_settings_enable_benchmark
  litert_lm_engine_settings_set_activation_data_type
  litert_lm_engine_settings_set_cache_dir
  litert_lm_engine_settings_set_enable_speculative_decoding
  litert_lm_engine_settings_set_gpu_context_low_priority
  litert_lm_engine_settings_set_kernel_batch_size
  litert_lm_engine_settings_set_litert_dispatch_lib_dir
  litert_lm_engine_settings_set_max_num_images
  litert_lm_engine_settings_set_max_num_tokens
  litert_lm_engine_settings_set_num_decode_tokens
  litert_lm_engine_settings_set_num_prefill_tokens
  litert_lm_engine_settings_set_parallel_file_section_loading
  litert_lm_engine_settings_set_prefill_chunk_size
  litert_lm_engine_settings_set_enable_neon_for_npu_greedy_sampling
  litert_lm_engine_settings_set_use_hw_cache_update_for_npu
  litert_lm_engine_settings_set_use_hw_masking_for_npu
  litert_lm_engine_settings_set_use_hw_ple_for_npu
  litert_lm_json_response_delete
  litert_lm_json_response_get_string
  litert_lm_responses_delete
  litert_lm_responses_get_num_candidates
  litert_lm_responses_get_response_text_at
  litert_lm_sampler_params_create
  litert_lm_sampler_params_delete
  litert_lm_sampler_params_set_seed
  litert_lm_sampler_params_set_temperature
  litert_lm_sampler_params_set_top_k
  litert_lm_sampler_params_set_top_p
  litert_lm_session_config_create
  litert_lm_session_config_delete
  litert_lm_session_config_set_apply_prompt_template
  litert_lm_session_config_set_audio_lora_path
  litert_lm_session_config_set_lora_path
  litert_lm_session_config_set_max_output_tokens
  litert_lm_session_config_set_sampler_params
  litert_lm_session_delete
  litert_lm_session_generate_content
  litert_lm_session_generate_content_stream
  litert_lm_session_get_benchmark_info
  litert_lm_set_min_log_level
  litert_lm_stream_chunk_get_error
  litert_lm_stream_chunk_get_text
  litert_lm_stream_chunk_is_final
DEFEOF

  cat >> "$DIR/c/BUILD" << 'BUILDEOF'

cc_binary(
    name = "libLiteRtLm.dylib",
    linkshared = True,
    # Pass .def file via win_def_file (Bazel native Windows attribute) —
    # linkopts /DEF: doesn't work because bazel's MSVC link.exe action
    # already owns the linker invocation and will clobber stray /DEF flags.
    win_def_file = "windows_exports.def",
    linkopts = select({
        "@platforms//os:macos": ["-Wl,-exported_symbol,_LiteRt*", "-Wl,-exported_symbol,_litert_lm_*"],
        "@platforms//os:ios": ["-Wl,-exported_symbol,_LiteRt*", "-Wl,-exported_symbol,_litert_lm_*"],
        "@platforms//os:linux": [
            "-Wl,--dynamic-list=$(location :dynamic_list.lds)",
        ],
        "//conditions:default": [],
    }),
    additional_linker_inputs = select({
        "@platforms//os:linux": [":dynamic_list.lds"],
        "//conditions:default": [],
    }),
    visibility = ["//visibility:public"],
    deps = [":engine"],
)

exports_files(["dynamic_list.lds", "windows_exports.def"])
BUILDEOF
  echo "  OK: Added cc_binary(linkshared=True) to c/BUILD with Linux dynamic-list + Windows .def"
else
  echo "  SKIP: c/BUILD already has shared lib target"
fi

# ── 4b. NPU executor flags: setters for the four NpuConfig options ──
# LiteRT-LM's NPU executor has four hand-written components: NEON greedy
# sampling, the mask update, the KV-cache update and the per-layer embedding
# lookup. Up to v0.19.1 all four defaulted to on, and this section added a
# setter for the mask only: Intel LunarLake/PantherLake needs it off (the HW
# mask path ended engine_create with 0xC0000409), and Intel's Gemma 4 26B for
# Panther Lake needs it on (npu_vendor_host.dart). v0.20.0 (fd79fb15) makes
# each an optional resolved from the bundle's LlmNpuExecutorMetadata, else off,
# and still exposes none in the C API. So every flag gets a setter here: until
# the new defaults are measured per vendor (0.20 migration decision D5) the
# Dart side passes the 0.19 values explicitly. An unset flag keeps upstream's
# resolution (metadata, else off).
NPU_FLAGS="enable_neon_for_npu_greedy_sampling use_hw_masking_for_npu use_hw_cache_update_for_npu use_hw_ple_for_npu"
grep -q 'std::optional<bool> use_hw_masking_for_npu' "$DIR/runtime/executor/llm_executor_settings.h" || {
  echo "  ERROR: section 4b: NpuConfig's flags are no longer std::optional<bool>" >&2
  exit 1
}
for flag in $NPU_FLAGS; do
  grep -q "std::optional<bool> $flag = std::nullopt;" "$DIR/runtime/executor/llm_executor_settings.h" || {
    echo "  ERROR: section 4b: NpuConfig has no optional $flag" >&2
    exit 1
  }
  if ! grep -q "litert_lm_engine_settings_set_$flag(" "$DIR/c/engine.h"; then
    sed -i.bak "/Creates a LiteRT LM Engine from the given settings/i\\
// Sets NpuConfig.$flag on the main executor (patch_c_api.sh section 4b).\\
// Unset, LiteRT-LM takes it from the bundle's NPU executor metadata, else off.\\
LITERT_LM_C_API_EXPORT\\
LiteRtLmStatusCode litert_lm_engine_settings_set_$flag(\\
    LiteRtLmEngineSettings* settings, bool value);\\
" "$DIR/c/engine.h"
    rm -f "$DIR/c/engine.h.bak"
  fi
  if ! grep -q "^LiteRtLmStatusCode litert_lm_engine_settings_set_$flag(" "$DIR/c/engine.cc"; then
    sed -i.bak "/^LiteRtLmStatusCode litert_lm_engine_settings_set_activation_data_type(/i\\
LiteRtLmStatusCode litert_lm_engine_settings_set_$flag(\\
    LiteRtLmEngineSettings* settings, bool value) {\\
  if (!IsValidEngineSettings(settings)) {\\
    return kLiteRtLmStatusInvalidArgument;\\
  }\\
  auto\\& exec = settings->settings->GetMutableMainExecutorSettings();\\
  litert::lm::NpuConfig config;\\
  auto current = exec.GetBackendConfig<litert::lm::NpuConfig>();\\
  if (current.ok()) {\\
    config = *current;\\
  }\\
  config.$flag = value;\\
  exec.SetBackendConfig(config);\\
  return kLiteRtLmStatusOk;\\
}\\
\\
" "$DIR/c/engine.cc"
    rm -f "$DIR/c/engine.cc.bak"
  fi
  grep -q "litert_lm_engine_settings_set_$flag(" "$DIR/c/engine.h" &&
    grep -q "^LiteRtLmStatusCode litert_lm_engine_settings_set_$flag(" "$DIR/c/engine.cc" || {
    echo "  ERROR: section 4b: an anchor moved; no set_$flag" >&2
    exit 1
  }
  echo "  OK: litert_lm_engine_settings_set_$flag"
done

# ── 4c. Add GPU smooth-UI knobs — gpu_context_low_priority + kernel_batch_size ──
# #364: on Android/OpenCL a GPU prefill monopolizes the Adreno GPU and starves
# the Flutter raster/compositor thread (repro'd on S23 Ultra: raster p95
# 6.8ms->123ms during a ~2s prefill). AdvancedSettings.gpu_context_low_priority
# lowers the inference GPU context priority (SetPriority(kLow)); hint_kernel_batch_size
# adds periodic GPU flushes so the compositor gets scheduling windows. Both are
# consumed at a0afb5a in llm_executor_settings_utils.cc:210-223 but the upstream
# C API doesn't expose them. Mirror the upstream set_enable_speculative_decoding
# idiom (engine.cc:500-509).
if ! grep -q "set_gpu_context_low_priority" "$DIR/c/engine.h"; then
  sed -i.bak '/Creates a LiteRT LM Engine from the given settings/i\
// Sets the ML Drift GPU priority to low. Only OpenCL (Android) reads it: on a\
// driver with cl_qcom_perf_hint / cl_qcom_priority_hint (Adreno) the context\
// gets the low performance and low priority hints (a lower performance\
// level requested from the driver); elsewhere with cl_khr_priority_hints the command\
// queue gets CL_QUEUE_PRIORITY_LOW_KHR, except on PowerVR, where it could hang\
// inference. It reorders submissions between contexts and does not preempt a\
// running dispatch; Metal and WebGPU ignore it. The Dart client does not set\
// it (more jank and a later first token on Adreno, #364).\
LITERT_LM_C_API_EXPORT\
LiteRtLmStatusCode litert_lm_engine_settings_set_gpu_context_low_priority(\
    LiteRtLmEngineSettings* settings, bool value);\
\
// Hints a GPU kernel batch size so the delegate periodically flushes, giving\
// the UI compositor scheduling windows during long GPU work (#364).\
LITERT_LM_C_API_EXPORT\
LiteRtLmStatusCode litert_lm_engine_settings_set_kernel_batch_size(\
    LiteRtLmEngineSettings* settings, int kernel_batch_size);\
' "$DIR/c/engine.h"
  rm -f "$DIR/c/engine.h.bak"
  echo "  OK: Added GPU smooth-UI knob setters to c/engine.h"
else
  echo "  SKIP: c/engine.h already has set_gpu_context_low_priority"
fi

if ! grep -q "set_gpu_context_low_priority" "$DIR/c/engine.cc"; then
  sed -i.bak '/^LiteRtLmStatusCode litert_lm_engine_settings_set_activation_data_type(/i\
LiteRtLmStatusCode litert_lm_engine_settings_set_gpu_context_low_priority(\
    LiteRtLmEngineSettings* settings, bool value) {\
  if (!IsValidEngineSettings(settings)) {\
    return kLiteRtLmStatusInvalidArgument;\
  }\
  auto\& main_settings = settings->settings->GetMutableMainExecutorSettings();\
  auto advanced_settings = main_settings.GetAdvancedSettings().value_or(\
      litert::lm::AdvancedSettings());\
  advanced_settings.gpu_context_low_priority = value;\
  main_settings.SetAdvancedSettings(advanced_settings);\
  return kLiteRtLmStatusOk;\
}\
\
LiteRtLmStatusCode litert_lm_engine_settings_set_kernel_batch_size(\
    LiteRtLmEngineSettings* settings, int kernel_batch_size) {\
  if (!IsValidEngineSettings(settings)) {\
    return kLiteRtLmStatusInvalidArgument;\
  }\
  auto\& main_settings = settings->settings->GetMutableMainExecutorSettings();\
  auto advanced_settings = main_settings.GetAdvancedSettings().value_or(\
      litert::lm::AdvancedSettings());\
  advanced_settings.hint_kernel_batch_size = kernel_batch_size;\
  main_settings.SetAdvancedSettings(advanced_settings);\
  return kLiteRtLmStatusOk;\
}\
\
' "$DIR/c/engine.cc"
  rm -f "$DIR/c/engine.cc.bak"
  for fn in set_gpu_context_low_priority set_kernel_batch_size; do
    grep -q "^LiteRtLmStatusCode litert_lm_engine_settings_${fn}(" "$DIR/c/engine.cc" || {
      echo "  ERROR: section 4c: the set_activation_data_type anchor moved; no $fn" >&2
      exit 1
    }
  done
  echo "  OK: Added GPU smooth-UI knob impls to c/engine.cc"
else
  echo "  SKIP: c/engine.cc already has set_gpu_context_low_priority"
fi

# ── 10. Apple GPU: no accelerator or sampler library is dlopened ──
#
# Native Assets bundles each dylib as `<X>.framework/<X>`, so a dlopen by
# basename finds nothing in an Apple app (and the old lib*.dylib symlinks were
# App Store ITMS-90432). Up to native-v0.19.1 section 10b rewrote LiteRT's
# Metal accelerator dlopen to our LiteRtLmMetalAccelerator.framework path (a
# name of our own: flutter_litert >= 3.4.0 ships LiteRtMetalAccelerator.framework
# for its own LiteRT, and an app holds one framework per name). From v0.20.0
# libLiteRtLm links the Metal accelerator in, so 10b compiles the dlopen path
# out on Apple instead (patches/litert_gpu_registry_apple.patch).

# 10a. sampler_factory.cc — DELIBERATELY NOT PATCHED.
#
# Patching the Metal sampler dlopen to find the framework binary was tried and
# crashed: EXC_BAD_ACCESS deep inside the inference pipeline (iPhone 16 Pro,
# Gemma 4 E2B GPU, temperature=0.0, 2026-04-30). The cause recorded at the time
# was a sampler dylib exporting only 3 of the 7 C ABI functions sampler_factory
# expects, so dlsym for UpdateConfig returned NULL and a later call through the
# half-built sampler vtable dereferenced uninitialized memory.
#
# That cause does not hold for the prebuilts this script now builds against:
# upstream's libLiteRtTopKMetalSampler.dylib exports 7 of 7 at v0.16.0 (macOS)
# and at v0.17.0 (macOS and iOS). The 3-of-7 dylib in upstream #2073 is the
# WebGPU sampler, which went from 3 to 7 exports in v0.17.0. Enabling the Metal
# GPU sampler therefore needs a fresh device run, not a wait for upstream.
#
# Until then, leaving the original "libLiteRtTopKMetalSampler.dylib" basename
# means dlopen on Apple cannot resolve it (Native Assets bundles a framework,
# not a flat .dylib), so sampler_factory.cc falls back to the CPU sampling
# path — same behavior we had pre-0.14.1. Inference still runs on the GPU
# accelerator; only the per-token argmax happens on CPU (~1-5 ms/token).

# 10b. LiteRT patches. gpu_registry.cc and the two backports live in LiteRT, a
# transitive Bazel dependency: the litert http_archive gets a `patches` list
# (applied at fetch, before upstream's own patch_cmds), and Bazel fails the
# fetch when a hunk does not apply — the loud failure a moved upstream line
# has to produce.
#   - patches/litert_gpu_registry_apple.patch: on Apple only the accelerator
#     linked into libLiteRtLm is registered and no accelerator library is ever
#     dlopened (flutter_litert in the same app; D1 of the 0.20 migration: no
#     Metal framework ships). Up to native-v0.19.1 this section also rewrote
#     the dlopen name to our framework path with a sed in patch_cmds; there is
#     nothing to dlopen now, so that is gone.
#   - patches/litert_libLiteRt_static_crt.patch (ours, Windows only in
#     effect): drops `features = ["-static_link_msvcrt"]` from libLiteRt's
#     cc_binary, so our --features=static_link_msvcrt builds libLiteRt.dll /MT
#     like LiteRtLm.dll and it imports no VC++ runtime. Upstream's /MD
#     libLiteRt.dll imports VCRUNTIME140_THREADS.dll (C11 threads, VC++ 14.38+),
#     the #456 failure on a machine without a recent redistributable and in
#     every plain Dart program, which ships none (D9).
#   - patches/litert_adreno_flash_decode_keys.patch: LiteRT 95d3d567b
#     (Gemma 4 float32 on Adreno 8xx). Not in the v0.20.1 pin 28e1e805, which
#     forked from main before it.
#   - patches/litert_gpu_cache_build_label.patch (ours, section 38, every
#     platform): the GPU program-cache key and the weight-cache identifier
#     name the build (program_cache_label.py: the ML Drift, LiteRT and
#     LiteRT-LM refs and a hash over the patches that change generated code
#     or converted weights), so an app upgraded across any of them rebuilds
#     its GPU caches once instead of restoring another build's kernels or
#     weights. The label is computed here, written into the copied patch and
#     beside the tree (flutter_gemma_gpu_cache_label.txt), and computed again
#     by verify_tarball_manifest.sh, which requires it in every delegate
#     binary; nobody edits it by hand. Section 34's Android |wgcheck2 stays
#     for section 34's own rule: it changes only when that check's meaning
#     does.
#   - patches/litert_intel_webgpu_no_dp4a.patch: LiteRT aec6afeb85, which
#     upstream reverted (9d3824510e, also in the pin): no int8 src-quantized
#     (dp4a) FC/conv on an Intel GPU, whose outputs are corrupted on D3D12
#     (Gemma 4 12B answered no text on Panther Lake, LiteRT-LM #4083). Drop it
#     once the dp4a path is fixed upstream, not when the pin moves.
#   - patches/litert_fully_connected_output_reshape.patch (ours, section 39,
#     every platform): FullyConnectedOperationParser::Parse attached the
#     output of an int8 (affine) or int4 (blockwise) FULLY_CONNECTED directly,
#     without the RESHAPE the float and runtime-weights branches insert when
#     the TFLite output has another shape than the node's (keep_num_dims =
#     false, a rank-2 output of a rank-3 input: the node writes BHWC(1, 1, 64,
#     288) into a tensor of BHWC(64, 1, 1, 288), and the GPU compile fails with
#     "Unable to parse bc coord for BATCH axis", status 3). Every int8 speech
#     model failed on the GPU that way (moonshine-tiny, whisper-tiny,
#     whisper-base, parakeet-ctc; #922). The fix is one helper,
#     AddFullyConnectedOutputs(), that attaches the output (and the RESHAPE
#     when needed) for every weight kind; each branch of Parse only picks the
#     operation and its attributes, and the CONV_2D-as-FC parser uses the same
#     helper. A fused activation now goes after the RESHAPE (nodes run in the
#     order they are created; before, on the float and runtime-weights paths,
#     the activation was created after the RESHAPE that reads its output), and
#     the weight type is read once, before the graph changes. The IR model
#     builder (convert_fully_connected.cc, off
#     unless use_ir_model) already had one tail for all kinds. LiteRT main
#     42b31da7f (2026-12-06) has the same int8/int4 branches.
#   - patches/litert_elementwise_constant_rank_reshape.patch (ours, section
#     40, every platform): a binary op of a runtime input and a constant
#     ([512, 1024] * [1, 1, 1024] -> [1, 512, 1024], Matcha's decoder) mapped
#     the input left-aligned, BHWC(512, 1, 1, 1024), and the output BHWC(1,
#     1, 512, 1024), so the op read the input in the output's layout (cosine
#     0.87 to the CPU in float32; #923). Only two runtime inputs of different
#     ranks were reshaped (IsBroadcastNeeded). Now the same path, with one
#     AddReshape() helper, also takes one runtime input and a constant when
#     the input's shape differs from the output's, or when the constant is
#     read as a BHWC tensor (rank 2 or 3, placed right-aligned) and on some
#     axis its placed size is neither 1 nor the input's size there, or when
#     a linear constant's size is not the input's C ([8] + const [8]: the
#     input is BHWC(8, 1, 1, 1); 0.07 off on Metal before) ([4, 8] +
#     const [4, 8] took the constant's first row for every row, and so did
#     [4, 8] + [4, 1] and [2, 4, 8] + [2, 1, 8]; measured on Metal with
#     one-op models, on native-v0.20.1 as well; [A, B, C] + [B, C], already
#     right, keeps the direct path). Only when the input and the output are
#     float32 (the reshape path types the op's output like the TFLite output,
#     int8 for a quantized one), the input is not broadcast itself (as
#     many elements as the output) and the constant is read right-aligned (a
#     scalar or float-convertible: ParseConstantInput(), split out of
#     ParseInputsWithConstTensor()). Not fixed, and wrong on native-v0.20.1
#     too: a runtime input that is broadcast itself ([1, 8] + [4, 1],
#     [4, 1] * [1, 1, 8] on Metal). The IR builder's IsBroadcastNeeded has the
#     same gap (not used here).
# v0.20.1 (LiteRT 28e1e805 = v2.4.1) contains aa9e40cd5 (WebGPU prefill_8,
# LiteRT-LM #4460), 435efa884 (Adreno 8xx FP32 watchdog) and 4be73079f
# (Exynos OpenCL AHWB import, LiteRT-LM #4423), whose backports this list
# carried on v0.20.0.
# Upstream LiteRT-LM v0.20.1 patches the litert archive itself
# (third_party/litert/litert.patch: the WGSL reserved word `active` in
# fused_sdpa_cache_update_kernel.cc renamed, and a duplicated out_past
# TensorHandle block there deleted), with Bazel's default -p0. One archive
# has one patch_args, so its patch joins our -p1 list as
# flutter_gemma_litert_upstream_p1.patch, the same diff with a/ and b/ added,
# applied first, as upstream applies it.
LITERT_PATCHES=(
  litert_gpu_registry_apple
  litert_libLiteRt_static_crt
  litert_adreno_flash_decode_keys
  litert_intel_webgpu_no_dp4a
  litert_gpu_cache_build_label
  litert_fully_connected_output_reshape
  litert_elementwise_constant_rank_reshape
)
# Section 34's LiteRT half (the OpenCL work-group limit in the ML Drift
# delegate) rides on this list, so a tree patched once queues exactly it. Only
# build_android.sh turns it on (LITERTLM_KERNEL_WG_PATCH=1): the work-group
# check is OpenCL's, and the delegate it patches is shared by every platform,
# so Apple, Linux and Windows builds leave it out (section 38's label differs
# between the two kinds of build for the same reason).
if [ "${LITERTLM_KERNEL_WG_PATCH:-0}" = "1" ]; then
  LITERT_PATCHES+=(litert_kernel_work_group_cap litert_compiled_model_work_group_retry)
fi
export WORKSPACE_FILE="$DIR/WORKSPACE"
# Upstream's own litert patch (v0.20.1), rewritten for -p1: every file header
# of a -p0 diff gets a/ or b/. Exactly one upstream patch is expected; any
# other shape stops the build below.
UPSTREAM_LITERT_PATCH="$DIR/third_party/litert/litert.patch"
if [ -f "$UPSTREAM_LITERT_PATCH" ]; then
  if grep -qE '^(--- a/|\+\+\+ b/|diff --git )' "$UPSTREAM_LITERT_PATCH"; then
    echo "  ERROR: section 10b: $UPSTREAM_LITERT_PATCH is no longer a -p0 diff; re-check how it joins our -p1 list" >&2
    exit 1
  fi
  # Only file headers: a "--- x" line followed by "+++ x" and a hunk header
  # (a removed line that starts with "-- " is left alone).
  python3 - "$UPSTREAM_LITERT_PATCH" "$DIR/flutter_gemma_litert_upstream_p1.patch" << 'PYEOF' || exit 1
import sys
lines = open(sys.argv[1]).read().split('\n')
headers = 0
for i in range(len(lines) - 2):
    if (lines[i].startswith('--- ') and lines[i + 1].startswith('+++ ')
            and lines[i + 2].startswith('@@')):
        # A created or deleted file keeps /dev/null on its missing side.
        if lines[i][4:].split('\t')[0] != '/dev/null':
            lines[i] = '--- a/' + lines[i][4:]
        if lines[i + 1][4:].split('\t')[0] != '/dev/null':
            lines[i + 1] = '+++ b/' + lines[i + 1][4:]
        headers += 1
if headers == 0:
    raise SystemExit("  ERROR: section 10b: no file header in " + sys.argv[1])
open(sys.argv[2], 'w').write('\n'.join(lines))
PYEOF
  LITERT_PATCHES=(litert_upstream_p1 "${LITERT_PATCHES[@]}")
fi
export LITERT_PATCH_LABELS="$(printf '//:flutter_gemma_%s.patch ' "${LITERT_PATCHES[@]}")"
[ -f "$WORKSPACE_FILE" ] || { echo "  ERROR: $WORKSPACE_FILE not found; section 10b cannot apply" >&2; exit 1; }
python3 << 'PYEOF2'
import os, re
ws = os.environ['WORKSPACE_FILE']
labels = os.environ['LITERT_PATCH_LABELS'].split()
with open(ws) as f:
    content = f.read()
name_idx = content.find('    name = "litert",\n')
if name_idx < 0:
    raise SystemExit("  ERROR: section 10b: no litert http_archive in WORKSPACE")
end_idx = content.find('\n)', name_idx)
block = content[name_idx:end_idx]
queued = re.findall(r'"(//:flutter_gemma_[a-z0-9_]+\.patch)"', block)
if queued:
    # A tree this script patched before. Its list must be exactly ours: an
    # older script's list names backports the pin already contains, which
    # would fail the fetch (or worse, a sed this version no longer expects).
    if queued != labels:
        raise SystemExit("  ERROR: section 10b: WORKSPACE queues %s, want %s; "
                         "start from a fresh LiteRT-LM tree" % (queued, labels))
    print("  SKIP: litert archive already queues our patches")
else:
    entries = ''.join('        "%s",\n' % l for l in labels)
    upstream = '    patches = ["@//third_party/litert:litert.patch"],\n'
    if 'patches = [' in block or 'patch_args' in block:
        # v0.20.1: exactly upstream's one -p0 patch, which our list carries
        # as flutter_gemma_litert_upstream_p1.patch. Anything else is new.
        if (block.count('patches = [') != 1 or upstream not in block
                or 'patch_args' in block
                or '//:flutter_gemma_litert_upstream_p1.patch' not in labels):
            raise SystemExit("  ERROR: section 10b: the litert archive's patches "
                             "changed upstream; merge our list into them")
        new_block = block.replace(upstream, '    patches = [\n' + entries +
                                  '    ],\n    patch_args = ["-p1"],\n', 1)
        content = content[:name_idx] + new_block + content[end_idx:]
    else:
        if '//:flutter_gemma_litert_upstream_p1.patch' in labels:
            raise SystemExit("  ERROR: section 10b: third_party/litert/litert.patch "
                             "exists but WORKSPACE does not apply it")
        content = content.replace(
            '    name = "litert",\n',
            '    name = "litert",\n    patches = [\n' + entries + '    ],\n'
            '    patch_args = ["-p1"],\n', 1)
    with open(ws, 'w') as f:
        f.write(content)
    for l in labels:
        print("  OK: litert archive applies patches/%s"
              % l.replace('//:flutter_gemma_', ''))
PYEOF2
for name in "${LITERT_PATCHES[@]}"; do
  [ "$name" = litert_upstream_p1 ] && continue
  cp "$(cd "$(dirname "$0")" && pwd)/patches/$name.patch" "$DIR/flutter_gemma_$name.patch"
done
# Section 38: the GPU cache label of this build, written into the queued patch.
# program_cache_label.py names the build by its pins, which must be this
# tree's, so the label verify_tarball_manifest.sh computes from the same file
# is the one compiled in.
LABEL_TOOL="$(cd "$(dirname "$0")" && pwd)/program_cache_label.py"
read -r LABEL_MD LABEL_LITERT LABEL_LM <<< "$(python3 "$LABEL_TOOL" pins)"
WS_MD="$(sed -n 's/^ML_DRIFT_COMMIT = "\([0-9a-f]*\)".*/\1/p' "$WORKSPACE_FILE")"
WS_LITERT="$(sed -n 's/^LITERT_REF = "\([0-9a-f]*\)".*/\1/p' "$WORKSPACE_FILE")"
TREE_LM="$(git -C "$DIR" rev-parse HEAD 2>/dev/null || true)"
if [ "$LABEL_MD" != "$WS_MD" ] || [ "$LABEL_LITERT" != "$WS_LITERT" ] || [ "$LABEL_LM" != "$TREE_LM" ]; then
  echo "  ERROR: section 38: program_cache_label.py pins ML Drift $LABEL_MD, LiteRT $LABEL_LITERT," >&2
  echo "         LiteRT-LM $LABEL_LM; this tree has $WS_MD, $WS_LITERT, ${TREE_LM:-no git HEAD}" >&2
  exit 1
fi
if [ "${LITERTLM_KERNEL_WG_PATCH:-0}" = "1" ]; then LABEL_KIND=android; else LABEL_KIND=other; fi
GPU_CACHE_LABEL="$(python3 "$LABEL_TOOL" "$LABEL_KIND")"
python3 - "$DIR/flutter_gemma_litert_gpu_cache_build_label.patch" "$GPU_CACHE_LABEL" << 'PYEOF' || exit 1
import sys
path, label = sys.argv[1], sys.argv[2]
text = open(path).read()
placeholder = "@FLUTTER_EDGE_AI_GPU_CACHE_LABEL@"
if text.count(placeholder) != 2:
    raise SystemExit("  ERROR: section 38: expected the label placeholder twice in " + path)
open(path, "w").write(text.replace(placeholder, label))
PYEOF
printf '%s\n' "$GPU_CACHE_LABEL" > "$DIR/flutter_gemma_gpu_cache_label.txt"
echo "  OK: section 38: GPU cache label $GPU_CACHE_LABEL ($LABEL_KIND)"

# ── 11. Qualcomm NPU options on Linux (HTP burst) ──
#
# CreateLiteRtNpuOptions (runtime/executor/npu/) sets the Qualcomm options —
# HTP burst mode, log level — under `#if defined(__ANDROID__)` only (upstream
# "Bug: 498622107"). On a Linux Qualcomm board (QCS8275) the dispatch then logs
# "Null Qualcomm options" and runs HTP in its default mode: Gemma 4 E2B decoded
# at 16.6 tok/s against the model card's 31.7. The vision executor already sets
# burst on every OS. A real diff, not a sed: when upstream moves this code the
# patch stops applying and the build fails here, instead of shipping unpatched.
NPU_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/npu_qualcomm_options_linux.patch"
if git -C "$DIR" apply --check "$NPU_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$NPU_PATCH"
  echo "  OK: Qualcomm NPU options apply on Linux too (HTP burst)"
elif git -C "$DIR" apply --reverse --check "$NPU_PATCH" 2>/dev/null; then
  echo "  SKIP: Qualcomm NPU options patch already applied"
else
  echo "  ERROR: $NPU_PATCH does not apply to this LiteRT-LM revision —" >&2
  echo "         CreateLiteRtNpuOptions moved; re-create the patch against it." >&2
  exit 1
fi

# ── 14. EmbeddingEngine response lengths (EmbeddingGemma 2) ──
# EmbeddingEngineImpl fills EmbeddingResponse.input_length and
# .truncated_length (runtime/core/embedding_engine_impl.cc), but the C API
# returns only the vector, so a caller cannot tell a truncated input from a
# whole one without tokenizing it again. Two getters, exported on every
# platform (LITERT_LM_C_API_EXPORT, and section 1's Windows .def):
#   litert_lm_embedding_response_get_input_length     -1 for NULL
#   litert_lm_embedding_response_get_truncated_length 0 when not truncated,
#                                                     -1 for NULL
# A real diff, applied like section 11, plus an anchor on the two fields it
# reads still being filled.
EMB_LEN_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/embedding_response_lengths.patch"
if git -C "$DIR" apply --check "$EMB_LEN_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$EMB_LEN_PATCH"
  echo "  OK: embedding responses report input and truncated lengths"
elif git -C "$DIR" apply --reverse --check "$EMB_LEN_PATCH" 2>/dev/null; then
  echo "  SKIP: embedding response lengths already applied"
else
  echo "  ERROR: $EMB_LEN_PATCH does not apply to this LiteRT-LM revision —" >&2
  echo "         c/embedding_engine.{h,cc} moved; re-create the patch against it." >&2
  exit 1
fi
EMB_IMPL="$DIR/runtime/core/embedding_engine_impl.cc"
for field in input_length truncated_length; do
  grep -qF "response.$field = embedding_output.$field;" "$EMB_IMPL" || {
    echo "  ERROR: section 14: EmbeddingEngineImpl no longer fills response.$field" >&2
    exit 1
  }
done

# ── 15. Windows: no C runtime descriptor crosses into libLiteRt.dll ──
# Since LiteRT-LM 9589b6b4 (first in v0.17.0) a bundle with a non-empty
# TF_LITE_AUX (every AOT NPU bundle) is loaded file-backed: a CRT descriptor
# reaches libLiteRt.dll, which links its own CRT, and the process ended with
# 0xC0000409 (LiteRT-LM #4023). Our patch for it is gone: upstream a48771d2
# (in v0.20.0) returns Unimplemented from CreateModelFromFileSection under
# `_WIN32 && LITERT_DYNAMIC_RUNTIME`, and the caller falls back to
# buffer-backed loading. Anchors only: the guard must be there, the only
# descriptor call must stay behind it, and the define must reach the file
# through @litert//litert/cc:litert_model (LiteRT puts LITERT_DYNAMIC_RUNTIME
# on that target under litert_runtime_link_mode=dynamic, which our Windows
# build sets). A guard whose define never arrives is the old crash.
MRL="$DIR/runtime/components/model_resources_litert_lm.cc"
grep -q 'defined(_WIN32) && defined(LITERT_DYNAMIC_RUNTIME)' "$MRL" || {
  echo "  ERROR: section 15: upstream's Windows buffer-backed fallback is gone from $MRL" >&2
  exit 1
}
nofd_callers="$(grep -rlE 'CreateLiteRtModelFromFd\(|LiteRtCreateModelFromFd\(|CreateFromFd\(' \
  --include='*.cc' "$DIR/runtime" "$DIR/c" | grep -v '_test\.cc$' | sed "s|^$DIR/||" | sort | tr '\n' ' ')"
[ "$nofd_callers" = "runtime/components/model_resources.cc runtime/components/model_resources_litert_lm.cc " ] || {
  echo "  ERROR: section 15: unexpected CreateFromFd callers: $nofd_callers" >&2
  exit 1
}
awk '/name = "model_resources_litert_lm"/,/^\)/' "$DIR/runtime/components/BUILD" \
  | grep -q '"@litert//litert/cc:litert_model"' || {
  echo "  ERROR: section 15: model_resources_litert_lm no longer depends on" \
    "@litert//litert/cc:litert_model, which carries LITERT_DYNAMIC_RUNTIME" >&2
  exit 1
}
echo "  OK: section 15: Windows loads AOT sections buffer-backed (upstream a48771d2)"

# ── 16. Rewind a cancelled conversation turn ──
# Conversation::CancelProcess leaves the session poisoned: every later task
# depends on the cancelled one and ends as cancelled too, so after "stop" the
# conversation answers nothing (upstream documents it as unsupported, still so
# on main). A session can undo that — RewindToCheckpoint restores the step and
# the task dependencies — but the Conversation hides its session. The patch:
# - saves a checkpoint right before each send's own prefill (after a thinking
#   refill, whose own rewind would otherwise erase it);
# - records in the C wrapper how each send ended (completed, cancelled,
#   failed), numbered so a late callback of an older send cannot overwrite it;
# - adds litert_lm_conversation_rewind_cancelled_turn (LITERT_LM_C_API_EXPORT,
#   and section 1's Windows .def): cancel whatever still runs, wait until every
#   task has ended (Conversation::WaitUntilDone, upstream since v0.19.0),
#   and only then decide — completed: nothing to do; cancelled: rewind to the
#   checkpoint and prefill the stopped exchange without decoding; anything
#   else: the caller deletes the conversation. Deciding before the wait read a
#   cancel that had not landed yet as "not cancelled" (#682 review).
# The checkpoint is saved after every task of the session has ended
# (WaitUntilDone), as upstream does before each synchronous save.
# The NPU executor rolled back one token at most up to v0.20.0, so the rewind
# failed there; the Dart client does not call it on the NPU and rebuilds
# instead. From v0.20.1 upstream turns a conversation's rewinding off on the
# NPU (ShouldEnableRewindingByDefault returns backend != NPU; the C API also
# turns it off for GPU_ARTISAN's autosized ring buffers) and checkpoints there
# with SaveContext / RestoreContext. This patch still refuses a conversation
# with rewinding off (Unimplemented, nothing changed), so the NPU keeps
# rebuilding; CPU and GPU keep rewinding as in v0.20.0.
#
# A real diff, applied like section 11, plus anchors on what it relies on: a
# moved upstream line fails the build here, not a user's next turn.
REWIND_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/conversation_rewind_cancelled_turn.patch"
if git -C "$DIR" apply --check "$REWIND_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$REWIND_PATCH"
  echo "  OK: a cancelled conversation turn can be rewound"
elif git -C "$DIR" apply --reverse --check "$REWIND_PATCH" 2>/dev/null; then
  echo "  SKIP: cancelled-turn rewind already applied"
else
  echo "  ERROR: $REWIND_PATCH does not apply to this LiteRT-LM revision —" >&2
  echo "         runtime/conversation/conversation.{h,cc} or" >&2
  echo "         c/conversation{.h,.cc,_internal.h} moved (re-create the patch)," >&2
  echo "         or the tree carries an older version of it (start from a clean" >&2
  echo "         checkout)." >&2
  git -C "$DIR" apply --check "$REWIND_PATCH" >&2 || true
  exit 1
fi
rewind_fail() {
  echo "  ERROR: section 16: $1" >&2
  exit 1
}
grep -qF 'absl::Status RewindCancelledTurn(' \
  "$DIR/runtime/conversation/conversation.h" ||
  rewind_fail "Conversation::RewindCancelledTurn is not in the tree after applying"
# The rewind un-poisons the session only because the checkpoint carries the
# task dependencies back; without that every later task still ends cancelled.
grep -qF 'last_task_ids_ = it->second.last_task_ids;' \
  "$DIR/runtime/core/session_advanced.cc" ||
  rewind_fail "SessionAdvanced::RewindToCheckpoint no longer restores last_task_ids_"
# The wait must not open before the callbacks have run: Conversation's
# WaitUntilDone is the session's, which waits for its active-task list to
# empty and, since v0.20.0 (4b63acd7), for its callbacks still queued
# (pending_callback_sessions_); a task's end state is now set before its
# callback runs, so the second condition is the one that matters.
grep -qF 'return execution_manager_lock->WaitUntilSessionDone(' \
  "$DIR/runtime/core/session_advanced.h" ||
  rewind_fail "SessionAdvanced::WaitUntilDone no longer waits for the session's tasks"
TEM="$DIR/runtime/framework/resource_management/threaded_execution_manager.cc"
grep -qF 'it->second->active_tasks.empty() &&' "$TEM" &&
  grep -qF '!pending_callback_sessions_.contains(session_id));' "$TEM" ||
  rewind_fail "WaitUntilSessionDone no longer waits for the session's tasks and queued callbacks"
# The CPU/GPU executor moves its step back by any number of tokens (the NPU
# one does not, and is never asked to).
grep -qF 'absl::Status LlmLiteRtCompiledModelExecutorBase::SetCurrentStep(int new_step) {' \
  "$DIR/runtime/executor/llm_litert_compiled_model_executor.cc" ||
  rewind_fail "the compiled-model executor's SetCurrentStep moved"

# ── 17. SentencePiece: a NUL byte in a BPE piece ──
# SentencePiece 0.2.2 (the WORKSPACE pin since LiteRT-LM v0.17.0) refuses any
# vocabulary piece containing '\0' ("piece must not include null character").
# Byte-level BPE vocabularies converted to SP_Tokenizer without byte_fallback
# carry byte 0x00 as a NORMAL piece (Qwen3-0.6B.litertlm before HF e6687177,
# FastVLM-0.5B.litertlm: id 188), so engine_create fails on them, while
# LiteRT-LM's own pip wheel, which links Google's internal SentencePiece,
# loads and answers them (LiteRT-LM #3865). Upstream SentencePiece's own fix
# (867f4ae8, #1308) only covers models with byte_fallback.
# The check guards Darts, which throws on a NUL byte in a key. A BPE model
# builds no trie over its pieces (a hash map, InitializePieces(false)); only
# its USER_DEFINED pieces reach one (the prefix matcher). The patch keeps the
# refusal there and for every other model type (Unigram's trie holds all its
# pieces) and drops it for the rest of a BPE vocabulary.
# A Bazel `patches=` on the sentencepiece archive: Bazel applies it before
# the archive's patch_cmds (still under src/) and fails the fetch when the
# hunk no longer applies, which is what a SentencePiece bump has to produce.
# support/tokenizer:sentencepiece_nul_piece_test pins both halves.
SP_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
sp_fail() {
  echo "  ERROR: section 17: $1" >&2
  exit 1
}
SP_PATCH_CHOICE_FILE="$(mktemp)"
if ! grep -q "flutter_gemma_sentencepiece_nul_piece.patch" "$WORKSPACE_FILE"; then
  SP_PATCH_CHOICE="$SP_PATCH_CHOICE_FILE" python3 << 'PYEOF' || exit 1
import os
ws = os.environ['WORKSPACE_FILE']
content = open(ws).read()
anchor = '    name = "sentencepiece",\n'
if content.count(anchor) != 1:
    raise SystemExit("  ERROR: section 17: the sentencepiece http_archive is not in WORKSPACE")
start = content.index(anchor)
end = content.find('\n)', start)
block = content[start:end]
# The patch is a diff against this release; a moved pin needs a new one.
if 'strip_prefix = "sentencepiece-0.2.2"' not in block:
    raise SystemExit("  ERROR: section 17: sentencepiece is no longer 0.2.2 — "
                     "re-check the NUL-piece refusal and re-create the patch")
if 'patches' in block:
    # LiteRT-LM v0.19.0 carries its own (third_party/sentencepiece/
    # sentencepiece.patch): it accepts exactly the one-byte piece "\0" when it
    # is NORMAL in a BPE model without byte_fallback — enough for Qwen3-0.6B
    # and FastVLM-0.5B, not for Phi-4-mini-instruct, whose vocabulary also
    # holds the merge "\0\0" (id 156344; "piece must not include null
    # character" on our v0.19.0 build). Ours goes second, against the
    # upstream-patched file and in its -p0 form (patch_args apply to both).
    upstream = 'patches = ["@//third_party/sentencepiece:sentencepiece.patch"]'
    if block.count(upstream) != 1:
        raise SystemExit("  ERROR: section 17: the sentencepiece archive has "
                         "patches other than upstream's NUL-piece one")
    if 'patch_args' in block:
        raise SystemExit("  ERROR: section 17: the sentencepiece archive sets "
                         "patch_args; re-create the on-upstream patch for it")
    content = content.replace(
        upstream,
        'patches = ["@//third_party/sentencepiece:sentencepiece.patch", '
        '"//:flutter_gemma_sentencepiece_nul_piece.patch"]', 1)
    open(ws, 'w').write(content)
    open(os.environ['SP_PATCH_CHOICE'], 'w').write('on_upstream')
    print("  OK: sentencepiece archive applies upstream's patch, then "
          "patches/sentencepiece_nul_piece_on_upstream.patch")
    raise SystemExit(0)
open(os.environ['SP_PATCH_CHOICE'], 'w').write('plain')
content = content.replace(
    anchor,
    anchor +
    '    patches = ["//:flutter_gemma_sentencepiece_nul_piece.patch"],\n'
    '    patch_args = ["-p1"],\n', 1)
open(ws, 'w').write(content)
print("  OK: sentencepiece archive applies patches/sentencepiece_nul_piece.patch")
PYEOF
else
  echo "  SKIP: sentencepiece NUL-piece patch already in WORKSPACE"
fi
# Which file the WORKSPACE entry names: against upstream's patch (v0.19.0
# on) or against the bare 0.2.2 source. A WORKSPACE patched by an earlier run
# keeps its choice, read back from the entry.
sp_choice="$(cat "$SP_PATCH_CHOICE_FILE")"
rm -f "$SP_PATCH_CHOICE_FILE"
if [ -z "$sp_choice" ]; then
  if grep -q 'sentencepiece.patch", "//:flutter_gemma_sentencepiece_nul_piece.patch"' "$WORKSPACE_FILE"; then
    sp_choice=on_upstream
  else
    sp_choice=plain
  fi
fi
if [ "$sp_choice" = on_upstream ]; then
  cp "$SP_SRC_DIR/patches/sentencepiece_nul_piece_on_upstream.patch" \
    "$DIR/flutter_gemma_sentencepiece_nul_piece.patch"
else
  cp "$SP_SRC_DIR/patches/sentencepiece_nul_piece.patch" \
    "$DIR/flutter_gemma_sentencepiece_nul_piece.patch"
fi
cp "$SP_SRC_DIR/sentencepiece_nul_piece_test.cc" \
  "$DIR/support/tokenizer/sentencepiece_nul_piece_test.cc"
SP_TOKENIZER_BUILD="$DIR/support/tokenizer/BUILD"
grep -q 'name = "sentencepiece_tokenizer",' "$SP_TOKENIZER_BUILD" ||
  sp_fail "support/tokenizer:sentencepiece_tokenizer moved"
grep -qF 'CreateFromProto(' "$DIR/support/tokenizer/sentencepiece_tokenizer.h" ||
  sp_fail "SentencePieceTokenizer::CreateFromProto is gone"
if ! grep -q '"sentencepiece_nul_piece_test"' "$SP_TOKENIZER_BUILD"; then
  cat >> "$SP_TOKENIZER_BUILD" << 'BUILDEOF'

cc_test(
    name = "sentencepiece_nul_piece_test",
    srcs = ["sentencepiece_nul_piece_test.cc"],
    deps = [
        ":sentencepiece_tokenizer",
        "@com_google_absl//absl/status",
        "@com_google_absl//absl/strings:string_view",
        "@com_google_googletest//:gtest_main",
        "@sentencepiece//:sentencepiece_model_cc_proto",
    ],
)
BUILDEOF
fi
echo "  OK: section 17 test target in support/tokenizer"

# ── 18. Rewind bookkeeping (upstream PR #4197: LiteRT-LM #3947, #4195) ──
# 0.19.0's RollBackProcessedTokens turns the token before a rewind target into
# a pending token with no embedding, and on a model that takes embeddings
# (Gemma 4 E2B) the next prefill writes its id into the embedding input: one
# KV cell is wrong after every section 16 rewind (measured 2026-10-28,
# -1.152 vs -0.792). The same PR restores last_prefill_token_id on rewind
# (#4195). v0.20.0 fixes the embedding half itself (0101cf3b,
# LookupPendingTokenEmbeddings), so the patch keeps only the #4195 half: both
# execution managers' SetCurrentStep restore last_prefill_token_id. Drop it
# once the pin has that too (LiteRT-LM #4195, #4197 still open).
grep -qF 'LookupPendingTokenEmbeddings(' "$DIR/runtime/executor/llm_litert_compiled_model_executor.cc" || {
  echo "  ERROR: section 18: upstream's pending-token embedding lookup (0101cf3b) is gone" >&2
  exit 1
}
REWIND4197_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/rewind_bookkeeping_4197.patch"
if git -C "$DIR" apply --check "$REWIND4197_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$REWIND4197_PATCH"
  echo "  OK: rewind restores the last prefill token (#4195)"
elif git -C "$DIR" apply --reverse --check "$REWIND4197_PATCH" 2>/dev/null; then
  echo "  SKIP: rewind bookkeeping (#4197) already applied"
else
  echo "  ERROR: $REWIND4197_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi

# ── 19. Android: the statically linked GPU accelerator is OpenCL only ──
# libLiteRtLm links runtime/executor:default_static_gpu_accelerator on Apple
# and Android. Up to v0.19.1 Android's was LiteRT's combined ML Drift
# accelerator (its WebGPU delegate made libLiteRtLm NEED libwebgpu_dawn.so).
# v0.20.0 (6cf79561) uses ml_drift_cl_gl_accelerator, as Google's own
# litertlm-android does: when OpenCL does not load it switches to OpenGL with
# one INFO log line and still reports "LiteRT GPU", and nothing tells the app
# which API runs (OpenGL is "Experimental, do not use" in LiteRT). That is a
# silent backend change, so Android stays on ml_drift_cl_accelerator ("GPU
# OpenCL"), the accelerator every Android build carried so far: without
# OpenCL the GPU load fails and says so (0.20 migration decision D2; an
# explicit OpenGL backend is research for later). build_android.sh checks the
# built library carries "GPU OpenCL" and not "Using OpenGL instead".
ANDROID_CL_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/android_static_gpu_opencl.patch"
grep -q 'name = "default_static_gpu_accelerator"' "$DIR/runtime/executor/BUILD" || {
  echo "  ERROR: section 19: runtime/executor:default_static_gpu_accelerator is gone" >&2
  exit 1
}
if git -C "$DIR" apply --check "$ANDROID_CL_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$ANDROID_CL_PATCH"
  echo "  OK: section 19: Android links the OpenCL-only GPU accelerator"
elif git -C "$DIR" apply --reverse --check "$ANDROID_CL_PATCH" 2>/dev/null; then
  echo "  SKIP: Android OpenCL-only accelerator already applied"
else
  echo "  ERROR: $ANDROID_CL_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi

# ── 20. Linux and Windows: no fused GPU sampler ──
# From v0.19.0 the TopK GPU samplers are compiled from ML Drift source and
# runtime/components:default_static_gpu_samplers links the WebGPU one into
# libLiteRtLm on every non-Apple, non-Android target, including the
# dynamic-link mode Linux and Windows use (litert_runtime_link_mode=dynamic).
# Against Google's prebuilt libLiteRtWebGpuAccelerator our libstdc++/MSVC
# build of the sampler crashed the first GPU decode: SIGSEGV in
# TopKWebGpuSampler::SampleToIdAndScoreBuffer on a T4, 0xC0000409 in
# LiteRtLm.dll on Arc B390 and Arc 140V. This leaves the sampler out in
# dynamic-link mode; the sampler factory samples on the CPU and the logits
# stay on the GPU. From v0.20.0 the accelerator is built from source with the
# same toolchain (upstream 769af92e), so the crash's premise may be gone; the
# section stays until a Linux and a Windows GPU decode run without it.
DESKTOP_SAMPLER_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/desktop_no_static_gpu_sampler.patch"
if grep -q 'name = "default_static_gpu_samplers"' "$DIR/runtime/components/BUILD"; then
  if git -C "$DIR" apply --check "$DESKTOP_SAMPLER_PATCH" 2>/dev/null; then
    git -C "$DIR" apply "$DESKTOP_SAMPLER_PATCH"
    echo "  OK: no fused GPU sampler in dynamic-link builds (Linux, Windows)"
  elif git -C "$DIR" apply --reverse --check "$DESKTOP_SAMPLER_PATCH" 2>/dev/null; then
    echo "  SKIP: no fused GPU sampler already applied"
  else
    echo "  ERROR: $DESKTOP_SAMPLER_PATCH does not apply to this LiteRT-LM revision" >&2
    exit 1
  fi
fi

# ── 21. XNNPACK: no pf32 SME2 GEMM / x32 SME2 LHS packing on Apple ──
# On SME2 CPUs (Apple M4/M5) XNNPACK's KleidiAI pf32 SME2 f32 GEMM gives
# thread-count-dependent results: up to 2.5 nat per token between sessions at
# 4 threads, a repeated wrong answer at other counts, 1 thread off on some
# models (google/XNNPACK#11789; doc/research/macos-cpu-nondeterminism-0.19.md
# on research/macos-cpu-nondeterminism-0.19). patches/
# xnnpack_pf32_sme2_apple.patch skips only those three SME2 branches when
# XNN_PLATFORM_MAC or XNN_PLATFORM_IOS; elsewhere it compiles to the same code.
# TensorFlow defines the XNNPACK repository this build uses (it comes before
# LiteRT's, which Bazel then skips), so the hook is a second patch on the
# org_tensorflow archive that adds our file to that tf_http_archive's
# patch_file. Both apply at fetch time without fuzz: a TensorFlow that moves
# the XNNPACK pin, or an XNNPACK whose config lines moved, fails the build
# until the patch is re-checked. Drop both when #11789 is fixed.
XNN_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
if ! grep -q "flutter_gemma_tensorflow_xnnpack_patch_file.patch" "$WORKSPACE_FILE"; then
  python3 << 'PYEOF' || exit 1
import os
ws = os.environ['WORKSPACE_FILE']
content = open(ws).read()
anchor = '    name = "org_tensorflow",\n'
if content.count(anchor) != 1:
    raise SystemExit("  ERROR: section 21: the org_tensorflow http_archive is not in WORKSPACE")
start = content.index(anchor)
end = content.find('\n)', start)
block = content[start:end]
upstream = 'patches = ["@//third_party/tensorflow:tensorflow.patch"]'
if block.count(upstream) != 1:
    raise SystemExit("  ERROR: section 21: org_tensorflow's patches are not upstream's one "
                     "tensorflow.patch; re-check how the XNNPACK patch is hooked in")
if 'patch_args' in block:
    raise SystemExit("  ERROR: section 21: org_tensorflow sets patch_args; the TensorFlow "
                     "patch is written for the default -p0")
new_block = block.replace(
    upstream,
    'patches = ["@//third_party/tensorflow:tensorflow.patch", '
    '"//:flutter_gemma_tensorflow_xnnpack_patch_file.patch"]', 1)
open(ws, 'w').write(content[:start] + new_block + content[end:])
print("  OK: org_tensorflow applies patches/tensorflow_xnnpack_patch_file.patch "
      "(XNNPACK gets patches/xnnpack_pf32_sme2_apple.patch)")
PYEOF
else
  echo "  SKIP: XNNPACK SME2 patch already hooked into org_tensorflow"
fi
cp "$XNN_SRC_DIR/patches/tensorflow_xnnpack_patch_file.patch" \
  "$DIR/flutter_gemma_tensorflow_xnnpack_patch_file.patch"
cp "$XNN_SRC_DIR/patches/xnnpack_pf32_sme2_apple.patch" \
  "$DIR/flutter_gemma_xnnpack_pf32_sme2_apple.patch"

# ── 32. TensorFlow patch_cmds run BAZEL_SH's bash (Windows) ──
# TensorFlow's tf_http_archive (third_party/repo.bzl, and XLA's copy) runs
# patch_cmds as ctx.execute(["bash", "-c", cmd]). On Windows CreateProcess
# searches System32 before PATH, so a GitHub runner starts the WSL launcher,
# which has no distribution, and the fetch of build_bazel_rules_android fails
# with an empty stderr; a machine without that launcher (the Panther Lake box)
# never sees it. From v0.20.0 libLiteRt and the WebGPU accelerator build from
# LiteRT's source, which fetches it. patches/tensorflow_repo_bazel_sh.patch
# runs BAZEL_SH when it is set (the Windows workflows set Git's bash) and plain
# bash otherwise, so Linux and macOS are unchanged. Hooked in after section
# 21's patch, the same way.
TF_SH_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
if ! grep -q "flutter_gemma_tensorflow_repo_bazel_sh.patch" "$WORKSPACE_FILE"; then
  python3 << 'PYEOF' || exit 1
import os
ws = os.environ['WORKSPACE_FILE']
content = open(ws).read()
anchor = '    name = "org_tensorflow",\n'
start = content.index(anchor)
end = content.find('\n)', start)
block = content[start:end]
after21 = ('patches = ["@//third_party/tensorflow:tensorflow.patch", '
           '"//:flutter_gemma_tensorflow_xnnpack_patch_file.patch"]')
if block.count(after21) != 1:
    raise SystemExit("  ERROR: section 32: org_tensorflow's patches are not upstream's "
                     "tensorflow.patch plus section 21's; re-check the hook")
new_block = block.replace(
    after21,
    after21[:-1] + ', "//:flutter_gemma_tensorflow_repo_bazel_sh.patch"]', 1)
open(ws, 'w').write(content[:start] + new_block + content[end:])
print("  OK: section 32: TensorFlow patch_cmds run BAZEL_SH (patches/tensorflow_repo_bazel_sh.patch)")
PYEOF
else
  echo "  SKIP: section 32 already hooked into org_tensorflow"
fi
cp "$TF_SH_SRC_DIR/patches/tensorflow_repo_bazel_sh.patch" \
  "$DIR/flutter_gemma_tensorflow_repo_bazel_sh.patch"

# ── 22. NPU executor: save every KV cache buffer of a conversation ──
# The NPU executor's CloneContext saved only the KV buffers its prefill
# signature takes, so a layer only decode reads kept the previous
# conversation's values (Gemma 4 E2B on the Qualcomm SM8750 bundle, DDP Galaxy
# S25 Ultra 2026-11-02, N1). Our patch is gone: upstream 9738e180 (in v0.20.0,
# LiteRT-LM #4355) saves every buffer of the active context group. Anchor only.
grep -q 'ActiveContextGroup().input_kv_cache_buffers' \
    "$DIR/runtime/executor/llm_litert_npu_compiled_model_executor.cc" || {
  echo "  ERROR: section 22: NPU CloneContext no longer saves the active group's" \
    "input_kv_cache_buffers (upstream 9738e180)" >&2
  exit 1
}
echo "  OK: section 22: NPU CloneContext saves every KV cache buffer (upstream 9738e180)"

# ── 23. How a turn ended: the turn-end record ──
# A streamed reply ends with the same final chunk whether the model ended it
# (stop token), it reached max_output_tokens (Tasks::Decode returns kDone for
# both), or its decode filled the context window (kMaxNumTokensReached, a
# normal completion while return_error_on_max_tokens_reached is off, which no C
# setter reaches). An input that does not fit ends with RESOURCE_EXHAUSTED (or,
# longer than the whole window, INVALID_ARGUMENT) and leaves the session failed:
# its failed prefill stays a dependency of every later task (measured on
# v0.19.0, macOS CPU and Metal). Section 16 read it as "failed, delete".
# Decode now marks a stop by max_output_tokens on its kDone Responses (a field,
# not a new TaskState, so every kDone consumer is unchanged); the conversation
# records how its last decode ended before the callback that reports it; the C
# wrapper turns that and the status into the LiteRtLmTurnEnd it keeps per send
# (section 16), with the absl code, behind
# litert_lm_conversation_get_last_turn_end. The over-long input is reported as
# RESOURCE_EXHAUSTED too, and rewind_cancelled_turn rewinds a conversation
# whose input did not fit to that turn's checkpoint, which makes it usable;
# after a turn that hit max_output_tokens or the window in its decode it
# changes nothing. A CPU/GPU executor refuses a prefill when every prefill
# signature is longer than the positions left (Gemma 4 E2B: 125 left, CPU and
# Metal; FunctionGemma 270M on Metal: 249), however short the input, which
# tasks.cc's own check lets through; upstream says FAILED_PRECONDITION, so the
# window reads as an error. Both such refusals in
# GetOptimizedPrefillWorkGroups say RESOURCE_EXHAUSTED: the turn ends
# context_full and is rewound like the others. Only these window checks (the
# two in tasks.cc, the two in GetOptimizedPrefillWorkGroups, and the
# conversation's own error for a prefill into a window a decode filled) mark
# their RESOURCE_EXHAUSTED with the payload kContextWindowFullPayload; a
# RESOURCE_EXHAUSTED without it (a failed allocation) ends the turn failed and
# is not rewound, and the C wrapper strips the payload from the error text the
# caller sees (probe commands turnend and exhausted, the latter on a build with
# a probe-only fault hook; mutations of each marking caught, 2026-11-04). A
# prefill or decode that fails
# after its benchmark turn started never ended that turn, so every later turn
# of the session failed with "Prefill turn prefill:N already started" (the
# Dart client always enables benchmark); tasks.cc forgets an unended turn's
# start on every exit. A send refused before it starts (a NULL argument, a
# message that is not JSON) is reported as kLiteRtLmTurnEndRefused with its
# status code instead of the end of the send before it; rewind_cancelled_turn
# still decides by the last send that started. Needs sections 16 and 18.
TURN_END_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/conversation_turn_end_record.patch"
if git -C "$DIR" apply --check "$TURN_END_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$TURN_END_PATCH"
  echo "  OK: conversations record how each turn ended"
elif git -C "$DIR" apply --reverse --check "$TURN_END_PATCH" 2>/dev/null; then
  echo "  SKIP: turn-end record already applied"
else
  echo "  ERROR: $TURN_END_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi

# ── 24. A prefill that reuses the KV positions a rewind left keeps its step ──
# After a rewind, a prefill whose input fully matched the processed tokens ran
# from the checkpoint's step and lost the matched tokens (Gemma 4 E2B, macOS CPU
# and Metal, 2026-11-04, probe convrewind). Our patch is gone: upstream
# e0dcad4e (in v0.20.0) calls SetCurrentStep(current_step) on that branch.
# Anchor only.
grep -q 'ABSL_RETURN_IF_ERROR(llm_executor_->SetCurrentStep(current_step));' \
    "$DIR/runtime/framework/resource_management/resource_manager.cc" || {
  echo "  ERROR: section 24: the full-match prefill no longer sets the executor's" \
    "step (upstream e0dcad4e)" >&2
  exit 1
}
echo "  OK: section 24: a prefill after a rewind keeps the matched step (upstream e0dcad4e)"

# ── 25. A new context starts a hybrid model's linear attention state at zero ──
# LFM2 keeps a convolution state (kv_cache_c_) beside its attention KV cache.
# Reset() and a new session only move the step to 0: enough for a KV cache,
# which is masked by position, but the convolution state of the previous
# conversation stayed, so every conversation after the first on one engine
# answered differently (LFM2.5-230M int8, macOS CPU and Metal, 2026-11-04,
# probe command xsession; a fresh engine always gave the first answer). The
# state was only cleared when its buffers were created. A prefill into an
# empty context (step 0, no processed tokens) now clears the buffers of type
# TYPE_LINEAR_ATTENTION in both states; attention-only models have none.
LINEAR_STATE_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/linear_attention_state_clear.patch"
if git -C "$DIR" apply --check "$LINEAR_STATE_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$LINEAR_STATE_PATCH"
  echo "  OK: a new context clears the linear attention state"
elif git -C "$DIR" apply --reverse --check "$LINEAR_STATE_PATCH" 2>/dev/null; then
  echo "  SKIP: linear attention state clear already applied"
else
  echo "  ERROR: $LINEAR_STATE_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi

# ── 26. The thinking constraint copies a user bitmap without its end() ──
# With thinking on, Tasks::Decode wraps the user constraint (the tool
# constraint, whenever a session has tools) in ThinkingBudgetConstraint. On
# the first decode step of a turn its ComputeMask copies the user mask's
# words(), begin() to end(), to add the start-of-thought token. Up to
# native-v0.19.1 that mask came from Google's prebuilt
# libGemmaModelConstraintProvider, whose vector is libc++'s {begin, size,
# capacity} (std::__u), while LiteRtLm.dll is MSVC STL ({first, last, end}):
# on Windows the element count was read as the end pointer, the copy threw
# std::length_error, and the process aborted (0xc0000409, fast-fail 7) on the
# first token of every thinking turn with tools (Intel's Gemma 4 12B on the
# Panther Lake NPU, 2026-11-12). The copy takes (vocab_size + 63) / 64 words
# from words().data() instead: the begin pointer and vocab_size sit at the
# same offsets in both layouts, and they are all CompositeLogitMask and the
# mask runner read. From native-v0.20.0 the tool constraint is LLGuidance's
# (section 29), built into this runtime with its own standard library, so no
# mask crosses a standard-library boundary any more; the copy stays because it
# is right for any BitmapLogitMask, and its test (a user bitmap holding more
# words than its vocabulary needs) runs in the Linux CI build. Applied on
# every target to keep one source tree.
THINKING_MASK_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/thinking_budget_user_bitmap_words.patch"
if git -C "$DIR" apply --check "$THINKING_MASK_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$THINKING_MASK_PATCH"
  echo "  OK: the thinking constraint copies a user bitmap by data() and vocab size"
elif git -C "$DIR" apply --reverse --check "$THINKING_MASK_PATCH" 2>/dev/null; then
  echo "  SKIP: thinking constraint user-bitmap fix already applied"
else
  echo "  ERROR: $THINKING_MASK_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi
if grep -q 'words().end()' \
    "$DIR/runtime/components/constrained_decoding/thinking_budget_constraint.cc"; then
  echo "  ERROR: section 26: thinking_budget_constraint.cc still reads a user mask's words().end()" >&2
  exit 1
fi

# ── 27. A multi-signature NPU KV cache in an OpenVINO buffer is aliased ──
# Intel's GlobalGraph-v3 bundles (gemma4-12B-it-Intel_PTL_NPU.litertlm) keep
# KV caches of several lengths in OpenVINO tensor buffers, which
# CreateAliasBuffer could not alias ("Unsupported tensor buffer type for
# cross-platform aliasing: 100"). Our backport is gone: upstream 3db1cfd0ab is
# in v0.20.0. Anchor only.
if ! grep -q 'IsUserCustomBuffer' \
    "$DIR/runtime/executor/npu/llm_litert_npu_compiled_model_executor_utils.cc"; then
  echo "  ERROR: section 27: CreateAliasBuffer has no custom-buffer branch" >&2
  exit 1
fi
echo "  OK: section 27: NPU KV caches in custom tensor buffers are aliased (upstream 3db1cfd0ab)"

# ── 28. Apple: Metal argument buffers on, as up to v0.19.1 ──
# v0.20.0 (upstream 08ec69e6) turns Metal argument buffers off in
# SetCommonGpuOptions for speed. Without them every buffer a kernel binds is a
# [[buffer(n)]] slot, and Apple GPUs have 31 (0-30): Gemma 4 E2B on Metal then
# failed engine_create with "'buffer' attribute parameter is out of bounds:
# must be between 0 and 30" (a kernel binding buffer(31) and buffer(32); FP32
# at 4096 tokens and FP16 at 2048, our v0.20.0 build on an M5 Pro,
# 2026-11-25). With them on, as every release up to v0.19.1 ran, the same
# build answers text, image, audio, tools, thinking and a stopped turn at
# ~120 tok/s. v0.20.2 (upstream #4886, third_party/ml_drift/
# metal_buffer_limits.patch) fixes that failure for argument buffers off:
# Metal's buffer arguments are 31, GpuModelBuilder::Split binds at most
# max(8, min(image, buffer)) - 4 tensors per kernel (27 on Metal, was 32) and
# Concat takes at most 27 inputs (was 28). We keep them on: every device run
# of this line is with them on, and Apple devices have not run upstream's
# mode (not measured here, correctness or speed). Drop this section after an
# A/B on a Mac and an iPhone with them off.
GPU_UTILS="$DIR/runtime/executor/litert_compiled_model_executor_utils.cc"
if grep -q 'gpu_options.SetUseMetalArgumentBuffers(false);' "$GPU_UTILS"; then
  sed -i.bak 's/gpu_options\.SetUseMetalArgumentBuffers(false);/gpu_options.SetUseMetalArgumentBuffers(true);  \/\/ flutter_edge_ai section 28/' "$GPU_UTILS"
  rm -f "$GPU_UTILS.bak"
fi
[ "$(grep -c 'SetUseMetalArgumentBuffers(true);  // flutter_edge_ai section 28' "$GPU_UTILS")" = 1 ] &&
  ! grep -q 'SetUseMetalArgumentBuffers(false)' "$GPU_UTILS" || {
  echo "  ERROR: section 28: SetCommonGpuOptions' Metal argument-buffer line moved" >&2
  exit 1
}
echo "  OK: section 28: Metal argument buffers on (Apple)"

# ── 29. Tool-call constraints from LLGuidance, not the prebuilt FST provider ──
# LiteRT-LM builds the Gemma 3, Gemma 4 and FunctionGemma tool-call
# constraints with Google's prebuilt libGemmaModelConstraintProvider (FST) by
# default. Its constraints know only "call a tool or not": every tool_choice
# but auto (none, required, a forced function, allowed tools; C API 1.1)
# fails the send with FailedPrecondition. With enable_fst_constraints=false the
# processors build them with LLGuidance, compiled from source here, which
# implements every tool_choice (0.20 migration decision D8). The flag goes into
# the tree's .bazelrc so every build of it gets it: the scripts here and both
# CI workflows. Upstream keeps FST the default pending its own validation
# (b/574011343); ours is the tool-call accuracy matrix of the migration.
grep -q 'name = "enable_fst_constraints"' "$DIR/build_config/BUILD" &&
  grep -q 'litert_lm_fst_constraints_disabled' "$DIR/runtime/conversation/model_data_processor/BUILD" || {
  echo "  ERROR: section 29: build_config:enable_fst_constraints is gone" >&2
  exit 1
}
if ! grep -q 'flutter_edge_ai section 29' "$DIR/.bazelrc"; then
  printf '\n# flutter_edge_ai section 29: tool-call constraints from LLGuidance\nbuild --//build_config:enable_fst_constraints=false\n' >> "$DIR/.bazelrc"
fi
echo "  OK: section 29: tool-call constraints from LLGuidance (enable_fst_constraints=false)"

# ── 31. FunctionGemma: tool-call arguments in the declared order (LLGuidance) ──
# With section 29 the tool-call grammar is LLGuidance's, which (upstream
# 9235f915) puts a tool call's arguments in alphabetical order, as Gemma 4's
# template renders them. FunctionGemma's templates render them in the order
# the tool declares them, and FunctionGemma 270M writes that order: forced into
# alphabetical order it chose worse argument values than under the FST provider
# (the D8 tool-call matrix, macOS CPU and Metal, 2026-11-25).
# patches/llg_fc_declared_argument_order.patch adds a declared-order mode to the
# FC grammar and turns it on for FunctionGemma only.
LLG_ORDER_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/llg_fc_declared_argument_order.patch"
if git -C "$DIR" apply --check "$LLG_ORDER_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$LLG_ORDER_PATCH"
  echo "  OK: section 31: FunctionGemma's tool-call arguments in the declared order"
elif git -C "$DIR" apply --reverse --check "$LLG_ORDER_PATCH" 2>/dev/null; then
  echo "  SKIP: section 31 already applied"
else
  echo "  ERROR: $LLG_ORDER_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi

# ── 33. Text LoRA sessions (upstream 4d4fd6e5 + backport of LiteRT-LM PR #2508) ──
# The public source (v0.20.0, v0.20.1 and main) refuses every text LoRA: ResourceManager
# returns "Lora is not supported." where its audio branch loads the adapter,
# and the LLM executor cannot load or bind one. Google's binaries can; upstream
# 4d4fd6e5 says the block that binds an active adapter is stripped from OSS
# builds. Part 1 is 4d4fd6e5 itself (main; v0.20.0 and v0.20.1 fork before it): zero LoRA
# buffers and a populated lora_param_tensor when no adapter is active (GPU
# output corruption on OpenCL and Metal otherwise). Part 2,
# patches/text_lora_sessions.patch, is LiteRT-LM PR #2508 (open upstream)
# rebased onto it, with the active adapter bound where the stripped block was;
# its header says what is ours. Drop part 1 at the first pin containing
# 4d4fd6e5, part 2 once upstream loads text LoRA itself. Comes last: it patches
# c/engine.cc and the executor after sections 1-31.
LORA_DIR="$(cd "$(dirname "$0")" && pwd)/patches"
for LORA_PATCH in "$LORA_DIR/litert_lm_zero_lora_buffers_4d4fd6e5.patch" \
    "$LORA_DIR/text_lora_sessions.patch"; do
  # The build scripts reuse a tree and reset it with `git checkout -f`, which
  # leaves the untracked files an earlier run's patch created (part 1 adds two
  # testdata files), and `git apply --check` then fails on "already exists".
  # When the patch is not applied, an untracked file it creates is such a
  # leftover: remove it so the patch can create it again.
  if ! git -C "$DIR" apply --reverse --check "$LORA_PATCH" 2>/dev/null; then
    for created in $(git -C "$DIR" apply --summary "$LORA_PATCH" | awk '$1 == "create" {print $4}'); do
      if [ -e "$DIR/$created" ] && ! git -C "$DIR" ls-files --error-unmatch "$created" >/dev/null 2>&1; then
        rm -f "$DIR/$created"
        echo "  section 33: removed $created left by an earlier run"
      fi
    done
  fi
  if git -C "$DIR" apply --check "$LORA_PATCH" 2>/dev/null; then
    git -C "$DIR" apply "$LORA_PATCH"
    echo "  OK: section 33: applied $(basename "$LORA_PATCH")"
  elif git -C "$DIR" apply --reverse --check "$LORA_PATCH" 2>/dev/null; then
    echo "  SKIP: section 33: $(basename "$LORA_PATCH") already applied"
  else
    echo "  ERROR: $LORA_PATCH does not apply to this LiteRT-LM revision" >&2
    exit 1
  fi
done
grep -q 'bound_active_lora = true;' "$DIR/runtime/executor/llm_litert_compiled_model_executor.cc" ||
  { echo "  ERROR: section 33: the active LoRA is not bound in RunSignature" >&2; exit 1; }

# ── ML Drift archive: upstream's own patch joins our -p1 list (v0.20.2) ──
# LiteRT-LM v0.20.2 patches the ml_drift archive itself
# (third_party/ml_drift/metal_buffer_limits.patch, #4886: Metal's buffer
# arguments are 31, texture arguments per Apple family, and
# GpuModelBuilder::Split binds at most max(8, min(image, buffer)) - 4 tensors
# per kernel on every API: 27 on Metal (was 32), on OpenCL 124 (was 128; Mali
# keeps its own 4), on WebGPU as low as 4 where the adapter allows 4-8 storage
# textures), with Bazel's default -p0. One archive has one
# patch_args, so, as section 10b does for the litert archive, its patch joins
# our -p1 list as flutter_gemma_ml_drift_upstream_p1.patch, the same diff with
# a/ and b/ added, queued first, as upstream applies it to the pristine tree.
# Sections 34, 35 and 37 then add theirs. Upstream's patch_cmds (v0.20.2 adds
# three: the gl/BUILD flatc include, no -ldl on Windows, and VulkanInfo's
# static_cast<uint32_t>(-1), which is why section 36 is gone) run after every
# patch. The patch changes generated GPU graphs (Metal; on OpenCL only a
# SPLIT of more than ~122 outputs, never on Mali; on WebGPU wide splits);
# section 38's label covers it through the LiteRT-LM ref.
export WORKSPACE_FILE="$DIR/WORKSPACE"
UPSTREAM_MD_PATCH="$DIR/third_party/ml_drift/metal_buffer_limits.patch"
[ -f "$UPSTREAM_MD_PATCH" ] || { echo "  ERROR: ml_drift: $UPSTREAM_MD_PATCH is gone; re-check the ml_drift archive's patches" >&2; exit 1; }
python3 - "$UPSTREAM_MD_PATCH" "$DIR/flutter_gemma_ml_drift_upstream_p1.patch" << 'PYEOF' || exit 1
import os, re, sys
src, dst = sys.argv[1], sys.argv[2]
def fail(msg):
    raise SystemExit("  ERROR: ml_drift upstream patch: " + msg)
lines = open(src).read().split('\n')
if any(l.startswith(('--- a/', '+++ b/')) for l in lines):
    fail(src + " is no longer a -p0 diff; re-check how it joins our -p1 list")
headers = 0
for i, l in enumerate(lines):
    m = re.match(r'^diff --git (\S+) (\S+)$', l)
    if m:
        lines[i] = 'diff --git a/%s b/%s' % (m.group(1), m.group(2))
        continue
    if (i + 2 < len(lines) and l.startswith('--- ') and lines[i + 1].startswith('+++ ')
            and lines[i + 2].startswith('@@')):
        if l[4:].split('\t')[0] != '/dev/null':
            lines[i] = '--- a/' + l[4:]
        if lines[i + 1][4:].split('\t')[0] != '/dev/null':
            lines[i + 1] = '+++ b/' + lines[i + 1][4:]
        headers += 1
if headers == 0:
    fail("no file header in " + src)
open(dst, 'w').write('\n'.join(lines))
ws = os.environ['WORKSPACE_FILE']
c = open(ws).read()
anchor = '    name = "ml_drift",\n'
if c.count(anchor) != 1:
    fail("the ml_drift http_archive is not in WORKSPACE")
start = c.index(anchor)
end = c.find('\n)', start)
block = c[start:end]
ours = '"//:flutter_gemma_ml_drift_upstream_p1.patch"'
upstream = ('    patches = [\n'
            '        # Enforce Metal\'s 31-buffer binding limit in GpuModelBuilder::Split\n'
            '        # when Metal argument buffers are disabled (#4886).\n'
            '        "@//third_party/ml_drift:metal_buffer_limits.patch",\n'
            '    ],\n')
if ours in block:
    print("  SKIP: ml_drift archive already queues upstream's patch as -p1")
else:
    if (block.count('patches = [') != 1 or upstream not in block
            or 'patch_args' in block):
        fail("the ml_drift archive's patches changed upstream; merge our list into them")
    block = block.replace(upstream, '    patches = [' + ours + '],\n'
                          '    patch_args = ["-p1"],\n', 1)
    c = c[:start] + block + c[end:]
    open(ws, 'w').write(c)
    print("  OK: ml_drift archive applies upstream's metal_buffer_limits.patch as -p1, first")
PYEOF

# ── 34. OpenCL work groups that do not fit the compiled kernel (Android) ──
# Some ML Drift ops choose their work group before the kernel is compiled and
# write it into the source (loop strides, local memory sizes), so it cannot be
# shrunk at dispatch. Adreno compiles a register-heavy kernel for fewer work
# items than the device limit, and the first dispatch then fails with
# CL_INVALID_WORK_GROUP_SIZE at the first decode. Measured on DDP with a
# diagnostic build of native-v0.19.1-c (2026-11-21): Gemma 4 E2B FP32 on a
# Galaxy S25 Ultra (Adreno 830): FullyConnected int8 (fc1x1_int8_weights) 256
# work items, the compiled kernel allows 192, 35 of 1287 nodes; any precision
# on a Galaxy A05s (Adreno 610): the RMSNorm reduction {1,1,512}, 384 at FP16
# and 320 at FP32. native-v0.20.0 fails the same way on the S25 Ultra
# ("Invalid work group size: {64, 4, 1}" = 256 work items; FullyConnected
# still picks 256 for quantized weights on Adreno gen 7 and later), and so
# does Google's litertlm-android 0.20.0 AAR (LiteRT-LM #4825). Upstream ML
# Drift main (2026-11-29) keeps e420a73d9's clamp of the RMSNorm work group to
# the device limit, but not its dispatch clamp (reverted in 0848ea1), and
# nothing compares a work group with CL_KERNEL_WORK_GROUP_SIZE;
# google-ai-edge/ml-drift#30 (ours) is open. The v0.20.1 pin 1b18771f (LiteRT
# v2.4.1) predates e420a73d9: its RMSNorm reduction branch and GetWorkGroup /
# GetWorkGroupConv clamp only by the per-axis limits, which the lowered total
# never reaches (the Adreno 610 failure). Section 37 carries e420a73d9 (as
# e9229fa8 has it after 0848ea1); this section's ML Drift patch applies on top.
# Up to native-v0.19.1-d this was section 28.
# patches/ml_drift_kernel_work_group_limit.patch (ml_drift archive): the
# OpenCL InferenceContext checks every kernel after tuning and after a restore
# from the program cache, and fails with the smallest limit as a status
# payload (key in ml_drift/common/gpu_info.h); FullyConnected keeps its work
# group within the device limit (RMSNorm and the generic work-group pickers
# clamp to it through section 37's e420a73d9).
# patches/litert_kernel_work_group_cap.patch (litert archive, queued by
# section 10b): the delegate lowers a process-wide work-group limit
# (std::atomic, a power of two, never below 64) and returns the error; every
# GpuModel built later in the process starts from a GpuInfo with that limit,
# whichever engine, model or Dart isolate builds it (speech graphs on the GPU
# too). What one create attempt found is kept per thread: begin_create,
# begin_attempt, CreateDefault and recorded all run inside one synchronous FFI
# call, which stays on one OS thread, so creates on several isolates at once
# each read only their own records.
# It does not rebuild in place: GraphToGpuModel cannot run twice on one graph
# (a second run SIGSEGVed in it on the S25, 2026-11-21). The weight-conversion
# contexts record the limit the same way. The program-cache key carries
# "|wgcheck2" ("|wgcheck1" in native-v0.20.0-a), so entries written without
# this check (native-v0.20.0 and earlier) are not looked up at all. One rule
# for this suffix: it changes only when the meaning of this section's check
# changes. Which build generated an entry's kernels is section 38's computed
# label, not this suffix. ML Drift's program-cache file is append-only: those
# entries stay
# in it, unread, and the first load after the upgrade adds a full set under
# the new keys (measured: 15.2 to 30.3 MB on a Galaxy S25 Ultra, 27.8 to
# 55.7 MB on a Pixel 8a); a later change of the suffix would add another, and
# an entry refused and rebuilt adds its rebuild. Only deleting the file (or
# the app's data) shrinks it. An entry whose kernels do not fit the limit
# (written before a later lowering) is refused: the limit is recorded, the
# entry (cache file identity, key) is skipped until a rebuild of it is
# stored, and the create fails, so the next attempt starts from a clean
# engine.
# patches/engine_create_kernel_work_group_retry.patch (c/engine.cc, Android):
# litert_lm_engine_create creates the engine again while each attempt makes
# progress: the limit ends below the one the attempt started with, or an entry
# not refused before in this create was refused. No error-text matching and no
# fixed count: the limit only goes down and the entries are finite, so an
# attempt without progress ends the loop and keeps its error. Each retry logs
# a WARNING with the error (kernel, both sizes) and its reason. The accessors
# are hidden. The lowered limit stays for the life of the process and is
# reported only by those WARNING lines in the native log (logcat): no C API
# call returns it.
# patches/litert_compiled_model_work_group_retry.patch (litert archive, queued
# by section 10b with the cap patch; native-v0.20.1-a): the exported
# LiteRtCreateCompiledModel, which apps call through the LiteRT C API (speech
# models on the GPU), creates the compiled model again under the same rule,
# with a WARNING per retry. Up to native-v0.20.1 only the engine create
# retried: Moonshine on the GPU of an Adreno 610 (Galaxy A05s) failed at the
# first create with status 3 (B128). LiteRT's in-process C++ API, which
# LiteRT-LM's executors use, reaches the create through the runtime's function
# table (kLiteRtRuntimeBuiltin), which the patch points at upstream's
# one-attempt create (LiteRtCreateCompiledModelOnce, hidden): the engine path
# is unchanged and its own retry rebuilds the whole engine. A failed attempt
# can leave the caller's options holding the failed model's weight loader
# (LiteRtCompiledModelT::Create publishes it there); every failed attempt
# restores the pointer, and the loop stops when an attempt consumed a scoped
# weight source. A request that includes the NPU creates once (its path can
# rewrite the model); a GPU request for a model that carries NPU dispatch ops
# is not told apart (no such model loads through this path today). The
# delegate's entry points are strong references, so a library linked without
# the delegate fails to link (libLiteRtLm links with -Wl,--no-undefined,
# LiteRT-LM c/BUILD); build_android.sh and
# verify_tarball_manifest.sh require the retry's WARNING text in
# libLiteRtLm.so.
# Per kernel (native-v0.20.1-a): the ML Drift check also reports every kernel
# that did not fit with its CL_KERNEL_WORK_GROUP_SIZE
# (kKernelWorkGroupLimitsPayload, "name=limit;..."). A kernel that takes its
# work group from GpuInfo's limit and can lay out fewer work items than the
# process-wide floor of 64 gets a limit of its own, never below its floor:
# flash_sdpa, floor 32 (it halves its query rows until they fit, sdpa_kernel.cc
# reads the limit; 32 is the floor every kernel is known to compute right at,
# mean_stddev_normalization computes x = 0 below it). Other kernels keep the
# process-wide limit with its floor of 64. Measured before this: Moonshine's
# encoder on the GPU of a Galaxy A05s (Adreno 610), whose compiled flash_sdpa
# allows 32 work items against the 64 it used, was below the floor, so nothing
# was recorded and no create was retried. A lowering of any limit counts as
# progress for both retries; their WARNING names every limit in force.
# Not covered, and loud rather than silent: ops that ignore the limit (a
# retry regenerates the same kernel and the error stands); GPU vision and
# audio encoders LiteRT-LM loads lazily after the engine create, which get no
# create retry.
# Only Android links the OpenCL delegate (section 19); Apple, Linux and
# Windows compile the same sources and never see the payload.
# The patches are written against ML Drift 1b18771f and LiteRT 28e1e805
# (LiteRT-LM v0.20.1; on v0.20.0 they were e9229fa8 and bf49eb62): a
# WORKSPACE that pins anything else fails here, before any fetch.
# Comes after section 33, which also patches c/engine.cc.
# On only with LITERTLM_KERNEL_WG_PATCH=1, which build_android.sh sets: the ML
# Drift and LiteRT halves change platform-neutral code and the program-cache
# key, so every other platform's build leaves them out (and section 10b's
# entry), and the check below proves its tree carries none of section 34.
if [ "${LITERTLM_KERNEL_WG_PATCH:-0}" != "1" ]; then
  wg_left=""
  # The three archive entries section 34 queues, by their exact labels.
  grep -qE 'flutter_gemma_(ml_drift_kernel_work_group_limit|litert_kernel_work_group_cap|litert_compiled_model_work_group_retry)\.patch' \
    "$WORKSPACE_FILE" && wg_left="WORKSPACE"
  grep -q 'flutter_edge_ai_kernel_work_group' "$DIR/c/engine.cc" && wg_left="$wg_left c/engine.cc"
  if [ -n "$wg_left" ]; then
    echo "  ERROR: section 34 is off (not an Android build), but $wg_left already carry it;" \
      "start from a fresh LiteRT-LM tree" >&2
    exit 1
  fi
  echo "  SKIP: section 34 (Android only: LITERTLM_KERNEL_WG_PATCH=1; delegate and engine.cc untouched)"
else
WG_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
python3 << 'PYEOF' || exit 1
import os, re
ws = os.environ['WORKSPACE_FILE']
c = open(ws).read()
def fail(msg):
    raise SystemExit("  ERROR: section 34: " + msg)
pins = {
    'ML_DRIFT_COMMIT': '1b18771f44c0be3d972847b31a80f6dc3d6964b5',
    'LITERT_REF': '28e1e805d5abc7ecd1951f8cf0fbde739cd6f709',
}
for name, want in pins.items():
    m = re.search(r'^' + name + r' = "([0-9a-f]+)"', c, re.M)
    if not m:
        fail(f"{name} is not in WORKSPACE")
    if m.group(1) != want:
        fail(f"{name} is {m.group(1)}, the patches are written for {want}; "
             "re-create patches/ml_drift_kernel_work_group_limit.patch and "
             "patches/litert_kernel_work_group_cap.patch and "
             "patches/litert_compiled_model_work_group_retry.patch against the new pin")
def block(name):
    anchor = '    name = "' + name + '",\n'
    if c.count(anchor) != 1:
        fail(f"the {name} http_archive is not in WORKSPACE")
    start = c.index(anchor)
    return start, c.find('\n)', start)
md_patch = '"//:flutter_gemma_ml_drift_kernel_work_group_limit.patch"'
if md_patch not in c:
    start, end = block('ml_drift')
    blk = c[start:end]
    pm = re.search(r'    patches = \[(.*?)\],\n', blk, re.S)
    if not pm or 'patch_args = ["-p1"]' not in blk:
        fail("the ml_drift archive has no -p1 patches list (upstream's patch makes one)")
    c = c[:start] + blk[:pm.end(1)] + ', ' + md_patch + blk[pm.end(1):] + c[end:]
    open(ws, 'w').write(c)
    print("  OK: section 34: ml_drift archive applies patches/ml_drift_kernel_work_group_limit.patch")
else:
    print("  SKIP: section 34: ml_drift archive already queues its patch")
# Post-check: each entry inside its own archive's block.
for name, entry in (('litert', '"//:flutter_gemma_litert_kernel_work_group_cap.patch"'),
                    ('litert', '"//:flutter_gemma_litert_compiled_model_work_group_retry.patch"'),
                    ('ml_drift', md_patch)):
    start, end = block(name)
    if entry not in c[start:end]:
        fail(f"the {name} archive does not list {entry}")
PYEOF
cp "$WG_SRC_DIR/patches/ml_drift_kernel_work_group_limit.patch" \
  "$DIR/flutter_gemma_ml_drift_kernel_work_group_limit.patch"
WG_RETRY_PATCH="$WG_SRC_DIR/patches/engine_create_kernel_work_group_retry.patch"
if git -C "$DIR" apply --check "$WG_RETRY_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$WG_RETRY_PATCH"
  echo "  OK: section 34: litert_lm_engine_create retries while an attempt lowered the work-group limit"
elif git -C "$DIR" apply --reverse --check "$WG_RETRY_PATCH" 2>/dev/null; then
  echo "  SKIP: section 34: engine create work-group retry already applied"
else
  echo "  ERROR: $WG_RETRY_PATCH does not apply to this LiteRT-LM revision" >&2
  exit 1
fi
if ! grep -q 'flutter_edge_ai_kernel_work_group_caps_text()' "$DIR/c/engine.cc"; then
  echo "  ERROR: section 34: litert_lm_engine_create has no work-group retry" >&2
  exit 1
fi
fi

# ---------------------------------------------------------------------------
# Section 35 (native-v0.20.1, every platform): ML Drift verifies a cached
# inference context with flatbuffers' default Verifier options, which accept at
# most 1,000,000 tables. A context of tens of thousands of GPU nodes holds more
# (Qwen3.5 0.8B/2B, LiteRT-LM 0.19-era exports: 10 of 12 subgraphs, 82-142 MB
# each for the 2B int8 file), so every restore fails with "Deserialization
# failed: DATA_LOSS", the graph is compiled again at every engine creation and
# SerializationProgramCache::Insert appends the new copy to the program-cache
# file, which never reclaims the old one (measured on native-v0.20.0, macOS
# Metal: 967 MB to 1.92 GB per creation; Adreno 616: 1.87 to 2.33 GB, 383 s
# each). LiteRT-LM #4178 (open); ML Drift main fad4e43 (2026-12-03) and the
# v0.20.1 pin 1b18771f verify the same way.
# patches/ml_drift_verifier_table_limit.patch (ml_drift archive) adds
# ml_drift/common/flatbuffer_verifier.h, whose InferenceContextVerifierOptions
# keeps the defaults but raises max_tables to max(1,000,000, size / 4) (each
# table starts with a 4-byte vtable offset, so a buffer of N bytes holds at
# most N / 4 tables, and verification stays linear in N), and uses it at the
# five places that verify a serialized context: RestoreDeserialized for
# OpenCL, OpenGL, Metal and WebGPU, and the OpenCL GetInOutRefs. Depth,
# alignment and size checks are unchanged. Not the CL compiled-program cache
# (program_cache.cc), which holds kernel binaries, not the graph.
# Runs after section 34 (Android only) and after the block that turns
# upstream's own ML Drift patch into our -p1 list: ours joins that list.
# ---------------------------------------------------------------------------
VT_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
python3 << 'PYEOF' || exit 1
import os, re
ws = os.environ['WORKSPACE_FILE']
c = open(ws).read()
def fail(msg):
    raise SystemExit("  ERROR: section 35: " + msg)
want = '1b18771f44c0be3d972847b31a80f6dc3d6964b5'
m = re.search(r'^ML_DRIFT_COMMIT = "([0-9a-f]+)"', c, re.M)
if not m:
    fail("ML_DRIFT_COMMIT is not in WORKSPACE")
if m.group(1) != want:
    fail(f"ML_DRIFT_COMMIT is {m.group(1)}, the patch is written for {want}; "
         "re-create patches/ml_drift_verifier_table_limit.patch against the new pin "
         "(or drop the section if upstream verifies with a size-scaled table limit)")
anchor = '    name = "ml_drift",\n'
if c.count(anchor) != 1:
    fail("the ml_drift http_archive is not in WORKSPACE")
entry = '"//:flutter_gemma_ml_drift_verifier_table_limit.patch"'
start = c.index(anchor)
end = c.find('\n)', start)
block = c[start:end]
if entry in block:
    print("  SKIP: section 35: ml_drift archive already queues its patch")
else:
    if entry in c:
        fail(f"{entry} is in WORKSPACE outside the ml_drift archive")
    pm = re.search(r'    patches = \[(.*?)\],\n', block, re.S)
    if not pm or 'patch_args = ["-p1"]' not in block:
        fail("the ml_drift archive has no -p1 patches list (upstream's patch makes one)")
    new_block = block[:pm.end(1)] + ', ' + entry + block[pm.end(1):]
    c = c[:start] + new_block + c[end:]
    open(ws, 'w').write(c)
    print("  OK: section 35: ml_drift archive applies patches/ml_drift_verifier_table_limit.patch")
start = c.index(anchor)
if entry not in c[start:c.find('\n)', start)]:
    fail(f"the ml_drift archive does not list {entry}")
PYEOF
cp "$VT_SRC_DIR/patches/ml_drift_verifier_table_limit.patch" \
  "$DIR/flutter_gemma_ml_drift_verifier_table_limit.patch"

# ---------------------------------------------------------------------------
# Section 37 (native-v0.20.1, every platform): LiteRT-LM v0.20.1 moved ML
# Drift back from e9229fa8 (what v0.20.0 shipped) to LiteRT v2.4.1's 1b18771f,
# 105 commits with merges. patches/ml_drift_backports_e9229fa8.patch carries
# the code part of the ones that fix a path a bundle here runs: e420a73d9 +
# 0848ea1 work-group clamps (section 34 depends on them), 21978fac and
# 21ae5d8c fake-quant, 07ad04e9 and f611a2b6 Adreno 850, 3629be90 Qualcomm
# WebGPU/Vulkan, 69e59264 storage-binding limit, 58234ec1 gpu_info_ on
# restore, b1903793 Metal argument buffers (section 28), 7483ad8a WebGPU
# mutex, 938b08d8 WebGPU buffer limit error, 6ac8b3d5 BatchedMatMul, b7f76926
# bilinear, 6f78f04b PowerVR conv width, 49301165 Apple MPP shape guard (M5,
# A19), f0863b8 Qualcomm OpenCL extensions (recordable-queue command buffers,
# performance and priority hints, the PowerVR priority guard), and 1d6d62e2's
# error message (the functional half of its LoRA fix is LiteRT a97cc0cca, in
# the pin). The patch header names every other commit between the two refs
# and why it is not carried (performance-only tuning, kernels not selected at
# 1b18771f, profiling and samples, OpenGL, clvk, docs and tests, upstream
# build wiring). This patch and the ML Drift ref are inputs of section 38's
# computed GPU cache label. It is queued right after upstream's own ML Drift
# patch, so sections 34 and 35 apply on top of both. Drop it when the pin
# contains e9229fa8.
# ---------------------------------------------------------------------------
python3 << 'PYEOF' || exit 1
import os, re
ws = os.environ['WORKSPACE_FILE']
c = open(ws).read()
def fail(msg):
    raise SystemExit("  ERROR: section 37: " + msg)
want = '1b18771f44c0be3d972847b31a80f6dc3d6964b5'
m = re.search(r'^ML_DRIFT_COMMIT = "([0-9a-f]+)"', c, re.M)
if not m or m.group(1) != want:
    fail(f"ML_DRIFT_COMMIT is {m.group(1) if m else 'missing'}, the patch is written for {want}")
anchor = '    name = "ml_drift",\n'
entry = '"//:flutter_gemma_ml_drift_backports_e9229fa8.patch"'
start = c.index(anchor)
end = c.find('\n)', start)
block = c[start:end]
if entry in block:
    print("  SKIP: section 37: ml_drift archive already queues its patch")
else:
    up = '"//:flutter_gemma_ml_drift_upstream_p1.patch"'
    pm = re.search(r'    patches = \[' + re.escape(up), block)
    if not pm or 'patch_args = ["-p1"]' not in block:
        fail("the ml_drift archive's -p1 list does not start with upstream's patch")
    c = c[:start] + block[:pm.end()] + ', ' + entry + block[pm.end():] + c[end:]
    open(ws, 'w').write(c)
    print("  OK: section 37: ml_drift archive applies patches/ml_drift_backports_e9229fa8.patch after upstream's")
PYEOF
cp "$VT_SRC_DIR/patches/ml_drift_backports_e9229fa8.patch" \
  "$DIR/flutter_gemma_ml_drift_backports_e9229fa8.patch"

# ---------------------------------------------------------------------------
# Section 42 (first built as the unpublished native-v0.20.1-b, first shipped in
# native-v0.20.2; every platform): a conversation switch on the
# CPU moves the live KV cache / state to the outgoing conversation instead of
# copying it (patches/executor_switch_context.patch, #920, LiteRT-LM #4933).
# ResourceManager saved the outgoing context with CloneContext(), which
# deep-copies every state buffer (LitertState::DeepCopy), and RestoreContext()
# then replaced the live host-memory state with the incoming one and freed
# it: one extra state per switch, and glibc kept the freed copies in its heap
# (Linux x86_64, Qwen3.5 0.8B at 4096 tokens, 100 switches: +217 MiB between
# two conversations in the C program of LiteRT-LM #4933; +931 to +2217 MiB in
# the example's open-sessions probe with four, #920).
# LlmExecutorBase::SwitchContext() is the old clone + restore (the NPU
# executor and every non-host state keep it); the compiled-model executor
# overrides it for a host-memory state that RestoreState() would replace,
# handing that state to the returned context. A context past step 0 without
# its state is refused. A failed switch gives the incoming context back to its
# handler when the executor has not consumed its state, and puts the previous
# context, state, sampler handling and (section 33) LoRA selection back; when
# that undo fails too, the status carries kContextSwitchUndoFailedPayload.
# ResourceManager, for a switch between separate contexts, refuses one whose
# outgoing context it could not store before touching the executor, stores a
# handler's processed context first (all of its context or none), and forgets
# its current handler when the undo failed or anything fails after the
# executor switched (storing the outgoing context, the audio context); for a
# switch between clones that share a processed context it forgets it when the
# runtime config/state update or the audio context fails. A handler whose
# shared processed context is not available (the executor still holds it after
# such a failure) is refused instead of restored without one. Known upstream
# case left as is: a failed audio save leaves the outgoing handler with its
# previous audio context. FakeLlmExecutor's new contexts get a processed
# context, as a real executor's do. Written against the tree after sections
# 16, 18, 23, 25 and 33; tests in
# runtime/executor:llm_litert_compiled_model_executor_test and
# runtime/framework/resource_management:resource_manager_test. Drop it when
# upstream stops copying on a CPU switch (LiteRT-LM #4933, open).
# ---------------------------------------------------------------------------
SWITCH_PATCH="$(cd "$(dirname "$0")" && pwd)/patches/executor_switch_context.patch"
RM_CC="$DIR/runtime/framework/resource_management/resource_manager.cc"
EXEC_CC="$DIR/runtime/executor/llm_litert_compiled_model_executor.cc"
switch_fail() {
  echo "  ERROR: section 42: $1" >&2
  exit 1
}
# The body of the compiled-model executor's method $1 (from its definition
# line to the closing brace at column 0).
exec_fn() {
  awk -v sig="LlmLiteRtCompiledModelExecutorBase::$1(" '
    index($0, sig) && /^[^ ]/ { on = 1 }
    on { print }
    on && /^}/ { exit }' "$EXEC_CC"
}
# Upstream premises the patch rests on, none of them in its hunks, each
# checked inside its own function: the move hands over the state CloneState()
# would copy, follows RestoreState()'s own swap, and the failure path relies
# on RestoreContext() installing the context before anything can fail and
# taking the state out only past step 0.
exec_fn CloneState | grep -qF '(output_heads > 1) ? decode_state_.get() : state_.get();' ||
  switch_fail "CloneState() no longer picks the state by output_heads alone"
exec_fn CloneState | grep -qF 'return active_state->DeepCopy();' ||
  switch_fail "CloneState() no longer deep-copies the state"
exec_fn RestoreState | grep -qF 'target = std::move(state);' ||
  switch_fail "RestoreState() no longer swaps the restored state in"
exec_fn RestoreContext | grep -qF 'llm_context_ = std::move(context_data);' ||
  switch_fail "RestoreContext() no longer installs the context first"
exec_fn RestoreContext | grep -qF 'if (llm_context_->runtime_state().current_step > 0) {' ||
  switch_fail "RestoreContext() no longer restores the state only past step 0"
grep -qF 'bool LitertState::IsHostMemory() const {' "$DIR/runtime/executor/litert/state.cc" ||
  switch_fail "LitertState::IsHostMemory() is gone"
grep -qF 'RET_CHECK(!HasProcessedContext())' \
    "$DIR/runtime/framework/resource_management/context_handler/context_handler.h" ||
  switch_fail "SharedProcessedContext::SetProcessedContext() no longer refuses a full slot (the pre-switch check mirrors it)"
if git -C "$DIR" apply --check "$SWITCH_PATCH" 2>/dev/null; then
  git -C "$DIR" apply "$SWITCH_PATCH"
  echo "  OK: section 42: a CPU conversation switch moves the live state"
elif git -C "$DIR" apply --reverse --check "$SWITCH_PATCH" 2>/dev/null; then
  echo "  SKIP: section 42 already applied"
else
  echo "  ERROR: section 42: $SWITCH_PATCH does not apply to this LiteRT-LM" >&2
  echo "         revision — the context switch in resource_manager.cc or the" >&2
  echo "         compiled-model executor's RestoreContext/RestoreState moved" >&2
  echo "         (re-create the patch)." >&2
  git -C "$DIR" apply --check "$SWITCH_PATCH" >&2 || true
  exit 1
fi

# ---------------------------------------------------------------------------
# Section 43 (#991, Android only, with section 34): Adreno wave memory, a
# backport of ml-drift 937dc5fd ("Adreno 6xx and higher optimized
# implementation for ucl_wave_memory", Apache-2.0;
# patches/ml_drift_adreno_wave_memory_937dc5f.patch, ml_drift archive, after
# every other ml_drift patch). At our pin cl/default's AdrenoSupportsWaveMemory
# returns false, so prefill FCs compile as ConvGeneric instead of
# ConvWaveMemory: Gemma 4 E4B prefill of 2,392 tokens took 14.5 s vs 2.8 s with
# Google's prebuilt accelerator on an Adreno 840. Drop this section when the
# ML Drift pin contains 937dc5fd.
if [ "${LITERTLM_KERNEL_WG_PATCH:-0}" = 1 ]; then
AW_SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
python3 << 'PYEOF' || exit 1
import os, re
ws = os.environ['WORKSPACE_FILE']
c = open(ws).read()
def fail(msg):
    raise SystemExit("  ERROR: section 43: " + msg)
m = re.search(r'^ML_DRIFT_COMMIT = "([0-9a-f]+)"', c, re.M)
if not m or m.group(1) != '1b18771f44c0be3d972847b31a80f6dc3d6964b5':
    fail("ML_DRIFT_COMMIT moved; re-create or drop patches/ml_drift_adreno_wave_memory_937dc5f.patch")
entry = '"//:flutter_gemma_ml_drift_adreno_wave_memory_937dc5f.patch"'
anchor = '    name = "ml_drift",\n'
if c.count(anchor) != 1:
    fail("the ml_drift http_archive is not in WORKSPACE")
start = c.index(anchor); end = c.find('\n)', start)
blk = c[start:end]
if entry not in blk:
    pm = re.search(r'    patches = \[(.*?)\],\n', blk, re.S)
    if not pm or '"//:flutter_gemma_ml_drift_kernel_work_group_limit.patch"' not in pm.group(1):
        fail("the ml_drift archive does not queue section 34's patch")
    c = c[:start] + blk[:pm.end(1)] + ', ' + entry + blk[pm.end(1):] + c[end:]
    open(ws, 'w').write(c)
    print("  OK: section 43: ml_drift archive applies the ml-drift 937dc5fd backport last")
else:
    print("  SKIP: section 43: already queued")
PYEOF
cp "$AW_SRC_DIR/patches/ml_drift_adreno_wave_memory_937dc5f.patch" \
  "$DIR/flutter_gemma_ml_drift_adreno_wave_memory_937dc5f.patch"
else
  echo "  SKIP: section 43 (Android only: LITERTLM_KERNEL_WG_PATCH=1; ml_drift archive untouched)"
fi

echo "Patch complete."
