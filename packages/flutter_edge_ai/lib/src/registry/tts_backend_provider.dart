import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/interface.dart' show SpeechSynthesizer;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show TtsModelSpec;

/// A pluggable TTS backend (LiteRT C API, or a third-party backend). Same
/// probe-chain shape as [EmbeddingBackendProvider]/[InferenceEngineProvider]:
/// selected by probing the TTS model spec, highest-priority first match.
///
/// Passed to `FlutterEdgeAi.initialize` via `ttsBackends:`.
abstract class TtsBackendProvider {
  /// Human-readable name for diagnostics / error messages.
  String get name;

  /// Selection precedence on overlap. Core backends use 0.
  /// A pinned installation (a catalog install) ignores it: its catalog's
  /// provider runs it.
  int get priority => 0;

  /// Whether this backend can serve [spec]. Probed by the registry.
  bool canHandle(TtsModelSpec spec);

  /// Build a runtime [SpeechSynthesizer] for [spec] + [config].
  Future<SpeechSynthesizer> createModel(
    TtsModelSpec spec,
    RuntimeConfig config,
  );
}
