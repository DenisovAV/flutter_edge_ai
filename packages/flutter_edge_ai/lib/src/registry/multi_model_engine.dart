import 'package:flutter_edge_ai/src/model.dart' show ModelFileType;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show InferenceModelSpec;
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show pinForLoad, selectProvider;
import 'package:flutter_edge_ai/src/registry/engine_registry.dart'
    show EngineRegistry;
import 'package:flutter_edge_ai/src/registry/inference_engine_provider.dart'
    show InferenceEngineProvider;
import 'package:meta/meta.dart' show internal;

/// Opt-in capability interface: an `InferenceEngineProvider` whose models can
/// be open side by side, which `FlutterEdgeAi.openModel` requires; and, the
/// same way, a `DecisionModelProvider` whose models can, which
/// `FlutterEdgeAi.openDecisionModel` requires.
///
/// An engine that implements this allows its `createModel` to run again while
/// models it built earlier are still open, and to be called again before an
/// earlier call has returned (it serialises what must be serialised), and
/// those models are independent: closing one leaves the others working. Each
/// holds its own weights and context, and the caller decides how many fit in
/// memory.
///
/// Kept separate from `InferenceEngineProvider` for the reason
/// `HuggingFaceResolverSource` is: engines `implements` the provider, so a new
/// member there would break every third-party engine. An engine opts in with
/// `implements InferenceEngineProvider, MultiModelEngine`, a decision
/// provider with `extends DecisionModelProvider implements MultiModelEngine`.
abstract interface class MultiModelEngine {}

/// The error every shell throws when no registered engine can run [spec].
///
/// For a `.task` or `.bin` model it also names the removal of MediaPipe's
/// LLM engine: no engine of this repository runs those files since
/// `flutter_edge_ai_mediapipe` 2.0.0.
@internal
StateError noInferenceEngineError(InferenceModelSpec spec) => StateError(
  'No inference engine can handle this model (ModelFileType.${spec.fileType.name}). '
  'Add the engine package to pubspec.yaml and pass it in inferenceEngines: '
  'of FlutterEdgeAi.initialize(...). Registered engines: '
  '${EngineRegistry.instance.registered.map((e) => e.name).join(", ")}.'
  '${switch (spec.fileType) {
    ModelFileType.task || ModelFileType.binary => ' $mediaPipeRemovalHint',
    _ => '',
  }}',
);

/// What [noInferenceEngineError] adds for a `.task` or `.bin` model.
@internal
const mediaPipeRemovalHint =
    'MediaPipe `.task` inference was removed in flutter_edge_ai_mediapipe '
    '2.0.0. Install a `.litertlm` build (installModelFromCatalog) or keep '
    'flutter_edge_ai_mediapipe ^1.4.0.';

/// The engine `FlutterEdgeAi.openModel` builds [spec] with: the one its
/// installation's catalog pin selects (design 13). Throws before any
/// native work when no engine can run [spec], or when the one that would
/// cannot keep several models open ([MultiModelEngine]).
@internal
Future<InferenceEngineProvider> requireMultiModelEngine(
  InferenceModelSpec spec,
) async {
  final engine = selectProvider(
    claiming: EngineRegistry.instance.claiming(spec),
    registered: EngineRegistry.instance.registered,
    pinned: await pinForLoad(spec),
    nameOf: (e) => e.name,
    displayName: spec.name,
  );
  if (engine == null) throw noInferenceEngineError(spec);
  if (engine is! MultiModelEngine) {
    throw UnsupportedError(
      'FlutterEdgeAi.openModel: the ${engine.name} engine does not support '
      'several open models (it does not implement MultiModelEngine). Use '
      'FlutterEdgeAi.getActiveModel() for this model.',
    );
  }
  return engine;
}
