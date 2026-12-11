import 'package:flutter_edge_ai/src/embedding/embedding_pass.dart'
    show EmbeddingPassDescriptor;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show EmbeddingModelSpec;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/utils/file_names.dart'
    show isSelfContainedEmbeddingFilename;
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;

/// A pluggable embedding backend (LiteRT C API + Gecko/EmbeddingGemma, ONNX,
/// or a third-party backend). Same probe-chain shape as
/// `InferenceEngineProvider`: selected by probing the embedding model spec,
/// highest-priority first match.
///
/// Passed to `FlutterEdgeAi.initialize` via `embeddingBackends:`. A backend
/// only DESCRIBES what to run ([describe]); core builds, hosts, validates and
/// closes the model, so every engine gets the same request checks and the
/// same close semantics.
///
/// Extend it (`final class MyBackend extends EmbeddingBackendProvider`);
/// `base`, so it cannot be implemented and a member added later reaches every
/// backend through its superclass.
abstract base class EmbeddingBackendProvider {
  const EmbeddingBackendProvider();

  /// Human-readable name for diagnostics / error messages.
  String get name;

  /// Selection precedence on overlap. Core backends use 0.
  /// A pinned installation (a catalog install) ignores it: its catalog's
  /// provider runs it.
  int get priority => 0;

  /// Whether this backend can serve [spec]. Probed by the registry.
  ///
  /// [spec] can be a single file that is not a container and has no
  /// tokenizer source (core asks while installing one, and loads one a
  /// backend said it reads without a tokenizer): decide without assuming a
  /// second file or a tokenizer source. A throw is reported as a
  /// [StateError] naming this backend.
  bool canHandle(EmbeddingModelSpec spec);

  /// Whether this backend, when it loads [spec], needs a separate tokenizer
  /// file for it.
  ///
  /// Core asks the backend it selected for [spec] — the one [canHandle] and
  /// [priority] pick, exactly as at load — while installing a model without a
  /// tokenizer file that is not a `.litertlm` or `.gguf` container, before
  /// anything is downloaded. [spec] has no tokenizer source when this is
  /// asked. `false` means its model file carries its tokenizer in a form this
  /// backend reads, or needs none (an image-only model): core then installs
  /// it as one file. `true` makes the install fail, naming this backend.
  /// Core asks again when it loads such a spec, of the backend it selects
  /// then: `true` (or a throw) refuses the load, naming that backend.
  ///
  /// The default is core's rule: only a `.litertlm` or `.gguf` container
  /// carries its own tokenizer. Core asks only about specs that are not
  /// containers, so in practice the default answers `true`; it is written
  /// as the rule so that it still answers right for a container. To load a
  /// file that is not a container without a tokenizer, a backend does both:
  /// claims such a spec in [canHandle] — that is how core finds it — and
  /// overrides this to answer `false`; it then loads the spec with no
  /// tokenizer path. Pure and synchronous, like [canHandle]: no
  /// file is opened; a throw fails the install, naming this backend.
  ///
  /// Decide by the install file name (`spec.files.first.filename`), not by
  /// [EmbeddingModelSpec.modelSource]: after a restart core restores the
  /// spec with the installed file as its source, and [canHandle] must claim
  /// it then as it did at install, or the loader selects another backend or
  /// none.
  bool needsTokenizerFile(EmbeddingModelSpec spec) =>
      !isSelfContainedEmbeddingFilename(spec.files.first.filename);

  /// Explicit accelerator requests this provider honours for [spec].
  ///
  /// Pure and synchronous; no loading or platform I/O. Core calls this once
  /// per request and owns cache identity. An unsupported non-NPU request uses
  /// the legacy CPU key and receives a not-applied notice. NPU always has its
  /// own key. Automatic requests reuse only non-NPU entries for the same model.
  /// A repeated CPU/GPU request can reuse its originating successful fallback.
  ///
  /// The default preserves existing CPU/NPU request handling. CPU and NPU
  /// membership do not change key normalization: CPU uses the CPU key and an
  /// explicit NPU request always reserves the NPU key. GPU membership opts
  /// into GPU keys, mandatory loaded-placement reporting, actual-placement
  /// recording for non-NPU requests and release-visible fallback warnings.
  /// Override for model-dependent capabilities, e.g. {cpu, gpu} for native
  /// GGUF. A provider advertising GPU must report the loaded accelerator in
  /// EmbeddingPassInfo.activeBackend; a descriptor alone is insufficient.
  Set<PreferredBackend> honouredBackends(EmbeddingModelSpec spec) => const {
    PreferredBackend.cpu,
    PreferredBackend.npu,
  };

  /// A pure description of what to run for [spec] with [config].
  ///
  /// Runs on the caller's isolate. Must not open native libraries, spawn
  /// isolates or download; it may resolve platform paths (path_provider), as
  /// the LLM engine does for its cache directory. Throws
  /// `EmbeddingLoadException` for a request this backend refuses — e.g. a
  /// modality in `config.supportImage` / `supportAudio` it cannot embed —
  /// which surfaces before any isolate exists.
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  );
}
