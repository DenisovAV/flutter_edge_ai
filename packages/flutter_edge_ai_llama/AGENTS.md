# llama.cpp adapter maintenance

Version 0.2.0 requires core 2.6.0+ through public engine libraries; 0.3.0 targets
llamadart `^0.29.0`, 0.4.0 to 0.6.0 `^0.30.0` and 0.7.0 `^0.35.0` (0.2.0 to 0.2.2 shipped on 0.20.1; 0.1.0 shipped on 0.17.5; 0.0.3 to 0.0.5 used SDK
0.15.1 / companion 0.15.0). Keep source qualification
separate from hosted consumer qualification. Inference routes by declared type.
LlamaEmbeddingBackend registers self-contained GGUF through core's embedding SPI; see doc/embeddings.md.

- Minimum Flutter follows core (3.47 from 0.2.2; core 2.9.4 from 0.6.0; the Dart floor stays 3.12, so the formatter's language version is unchanged). Connector CI pins Flutter 3.47.5 (the workspace needs >=3.47.5 since flutter_edge_ai_mediapipe 2.0.0; the non-workspace source qualification stays on 3.47.1)
  for reproducible checks; verify.py also reads the workspace SDK from `.fvmrc`. Do not raise the whole workspace floor for this adapter.
- Run `python3 tool/verify.py contracts` and `python3 tool/verify.py package`.
  The latter validates hosted consumers without workspace resolution or overrides.
- Shipped code uses `engine.dart` and conditional `engine_web.dart`, never core src.
- Public exports are the inference provider, embedding backend, projector resolver,
  the experimental Hexagon skeleton-directory callback (`LlamaHexagonAssetsDir`)
  and image generator provider ([image generation](doc/image_generation.md)). Tool messages use core types.
- Hexagon NPU (0.7.0, experimental, Android arm64): no backend fallback; the
  skeleton directory is kept per process once the callback returned it; the
  example app owns packaging (`stageHexagonAssets<Variant>`, `HexagonAssets.kt`).
  Claim support per phone and model only from the device smoke test's placement
  check ([platforms.md](doc/platforms.md#hexagon-npu)).
  Implementation classes and diagnostics stay internal; the loader factory is internal and test-only.
- Model/device lanes require machine-reported execution of the selected smoke.
  Optional features use `verify.py capabilities` with explicit compatible fixtures.
- Apple/Android CI CPU profiles use one thread. Apple CPU lanes disable Metal
  enumeration with `GGML_METAL_DEVICES=0`; this is not GPU qualification.
- Native source ownership stays in llamadart-native; Web assets in llama-web-bridge-assets.
  Do not patch downloaded SDKs, runtimes or models to pass tests.
- Consumers retain `[llama_cpp]` in root hooks as defence in depth. SDK ^0.35.0
  chooses it automatically for this graph and rejects explicit LiteRT-LM collisions.
  Settings do not propagate. Apple workspace apps declare the companion directly
  in the app and hooks in the root; inconsistent companion choices remain unqualified.
- Keep [platforms.md](doc/platforms.md) current; qualification history belongs in the PR.
- Publication, ownership, copyright and bundle IDs require maintainer decisions.

- The SDK constraint is `^0.35.0` (`>=0.35.0 <0.36.0`); the Apple companion
  is exact (`0.35.0`, native `v1.2.0-2`, llama.cpp v1.2.0). Pub enforces the companion's
  SDK constraint (`>=0.35.0 <0.36.0`), and the Apple hook validates its
  SwiftPM package. Consumer Web setup stages and checks assets with
  `dart run llamadart:web_setup --no-index-html` (currently `v0.1.114`), and
  `tool/validate_web_build.py` checks release builds via `llamadart:web_setup --check --no-index-html --web-dir`
  against the consuming app's resolved SDK. Preserve historical
  0.15.1 / 0.15.0 and 0.17.5 / 0.17.3 evidence without relabeling it.
  SDK 0.35.0 constrains workspace hooks/code_assets below 3.0. Never silently
  widen these constraints.
  On an SDK upgrade, recheck that llamadart's automatic CPU targets
  (`resolvePreferredBackendForLoad`) still equal `nativeEmbeddingAutoUsesCpu`:
  the automatic-CPU warning is silenced on exactly that set.
  0.0.6 also refuses explicit GPU embeddings on Android, iOS simulators
  and macOS x64/Rosetta; the latter is a conservative guard for upstream-reported
  Intel/AMD Metal corruption, not measured EG2 corruption. macOS arm64 is unaffected.
