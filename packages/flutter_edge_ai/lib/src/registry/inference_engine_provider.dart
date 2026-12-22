import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/interface.dart' show InferenceModel;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show InferenceModelSpec;

/// A pluggable inference engine (LiteRT-LM `.litertlm`, ONNX, GGUF, the OS's
/// built-in models, or a third-party engine).
///
/// Implemented in an engine package (e.g. flutter_edge_ai_litertlm) and passed
/// to `FlutterEdgeAi.initialize` via `inferenceEngines:`. Core selects an engine
/// by probing: the first registered engine (highest [priority]) whose
/// [canHandle] returns true for the active model spec wins. There is NO central
/// file-type map — a third-party engine self-selects with zero core changes.
abstract class InferenceEngineProvider {
  /// Human-readable name for diagnostics / error messages (e.g. 'LiteRT-LM').
  String get name;

  /// Selection precedence on overlap. Core engines use 0; a third party raises
  /// this to take precedence for a spec both could handle.
  /// A pinned installation (a catalog install) ignores it: its catalog's
  /// provider runs it.
  int get priority => 0;

  /// Whether this engine can run [spec]. Probed by the registry.
  bool canHandle(InferenceModelSpec spec);

  /// Build a runtime [InferenceModel] for [spec] + [config].
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  );
}
