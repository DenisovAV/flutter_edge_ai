import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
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
/// For a `.task` or `.bin` model it adds a hint: when the installed file is
/// a `.litertlm` one, that it was installed under the wrong `fileType`;
/// otherwise the removal of MediaPipe's LLM engine, since no engine of this
/// repository runs those files from `flutter_edge_ai_mediapipe` 2.0.0.
@internal
StateError noInferenceEngineError(InferenceModelSpec spec) {
  final registered = EngineRegistry.instance.registered
      .map((e) => e.name)
      .toList();
  final hint = switch (spec.fileType) {
    ModelFileType.task || ModelFileType.binary => ' ${_fileTypeHint(spec)}',
    _ => '',
  };
  return StateError(
    'No inference engine can handle this model (ModelFileType.${spec.fileType.name}). '
    'Add the engine package to pubspec.yaml and pass it in inferenceEngines: '
    'of FlutterEdgeAi.initialize(...). '
    '${registered.isEmpty ? 'No engines are registered.' : 'Registered engines: ${registered.join(", ")}.'}'
    '$hint',
  );
}

/// The hint for a `.task` or `.bin` [spec]: a `.litertlm` file declared
/// under `installModel`'s `task` default, or the MediaPipe removal.
String _fileTypeHint(InferenceModelSpec spec) {
  final files = spec.files;
  final filename = files.isEmpty ? '' : files.first.filename;
  if (filename.toLowerCase().endsWith('.litertlm')) {
    return 'The model file $filename is a `.litertlm` file: install it with '
        'fileType: ModelFileType.litertlm (installModel defaults to '
        'ModelFileType.task).';
  }
  return mediaPipeRemovalHint();
}

/// What [noInferenceEngineError] adds for a `.task` or `.bin` model that is
/// not a `.litertlm` file. The 1.x engine ran `.task` on Android, iOS and
/// the web only, so the advice to stay on it is given there alone.
@internal
String mediaPipeRemovalHint() {
  const removed =
      'MediaPipe `.task` inference was removed in flutter_edge_ai_mediapipe '
      '2.0.0. Install a `.litertlm` build (installModelFromCatalog)';
  final ranTask =
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;
  return ranTask
      ? '$removed or keep flutter_edge_ai_mediapipe ^1.4.0 (core 2.9.x).'
      : '$removed.';
}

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
