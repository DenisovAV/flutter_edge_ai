# LlmMetadata fixtures

The `LlmMetadataProto` section of published `.litertlm` bundles, read by HTTP
range at the revisions `model_registry/models/*.yaml` pins (2026-12-25), for
`test/adapter/bundle_native_tools_test.dart`. Each file is the section's bytes
as they are in the bundle; its Jinja template is what
`liteRtLmNativeToolTemplates` matches by sha256. Each `.header` file is the
bundle's container header (its bytes up to the header end), whose sha256 the
list also matches; `LFM2.5-1.2B-JP_int4_v0200.header` (`litert-community/LFM2.5-1.2B-JP`
@ `7b987002`) is a build with the Instruct build's size and `LlmMetadata`
that was not run, so it must not match.

| File | Repo, revision |
|---|---|
| `Qwen3.5-0.8B_mixed48_h1024`, `Qwen3.5-0.8B_dynamic_wi8_afp32` | `litert-community/Qwen3.5-0.8B` @ `7c656dc9` |
| `Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096` | registry `qwen2.5-1.5b-instruct`, variant `q8-ekv4096` |
| `Qwen3-0.6B_dynamic_wi4b32_afp32` | registry `qwen3-0.6b`, variant `dynamic-int4` |
| `LFM2.5-1.2B-Instruct_int4_v0200`, `LFM2.5-1.2B-Thinking_int4_v0200`, `LFM2.5-350M_int4_v0200`, `LFM2-700M_int4_v0200`, `LFM2.5-2.6B_int4_v0200`, `LFM2.5-230M_int4_v0200` | the registry's `lfm2*` entries, `int4-v0200` variants |
| `functiongemma-270M-it` | registry `functiongemma-270m-it` |
