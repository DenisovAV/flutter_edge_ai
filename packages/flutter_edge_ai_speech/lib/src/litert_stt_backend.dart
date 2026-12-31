import 'package:flutter_edge_ai/engine.dart';
import 'package:path_provider/path_provider.dart'
    show getApplicationCacheDirectory;

import 'catalog/speech_catalog.dart' show LiteRtSpeechModels;
import 'catalog/speech_hugging_face_resolver.dart';
import 'litert/litert_speech_recognizer.dart';
import 'litert/stt_litertlm_container.dart';
import 'model/stt_model_profile.dart';

/// LiteRT C API STT backend. Sole STT backend (a bare `.tflite`, or a
/// `.litertlm` container holding one) — the *model* is
/// selected by [SttModelSpec.sttModelType] (mirrors [InferenceModelSpec.modelType]),
/// not by the backend, so `canHandle` is unconditionally `true`.
///
/// Pure factory; core owns the singleton lifecycle via
/// [SpeechRecognizer.addCloseListener]. Mirrors `LiteRtEmbeddingBackend`.
class LiteRtSttBackend
    implements
        SttBackendProvider,
        ModelCatalogSource,
        HuggingFaceResolverSource {
  const LiteRtSttBackend();

  @override
  String get name => 'LiteRT STT';

  /// The speech-to-text models this backend runs, pinned to Hugging Face commits:
  /// [LiteRtSpeechModels.sttCatalog]. `FlutterEdgeAi.catalog` includes it once
  /// the backend is passed to `initialize`.
  @override
  ModelCatalog get modelCatalog => LiteRtSpeechModels.sttCatalog;

  /// Resolves a speech catalog repo for `installStt().fromHuggingFace`.
  @override
  HuggingFaceResolver get huggingFaceResolver =>
      const LiteRtSpeechHuggingFaceResolver.stt();

  @override
  int get priority => 0;

  @override
  bool canHandle(SttModelSpec spec) => true; // sole STT backend

  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async {
    // An ORT-GenAI folder reaches this backend, which claims every spec,
    // when nothing ahead of it claims the folder: a Whisper one only when
    // OnnxSttBackend is not registered. Said so, instead of a LiteRT load
    // failure on a JSON file.
    if (_isOrtGenAiFolder(config.modelPath)) {
      throw UnsupportedError(
        spec.sttModelType == SttModelType.whisper
            ? '${config.modelPath} is an ORT-GenAI folder, which LiteRT does '
                  'not run: register OnnxSttBackend from flutter_edge_ai_onnx '
                  '(FlutterEdgeAi.initialize(sttBackends: [...]))'
            : '${config.modelPath} is an ORT-GenAI folder of a '
                  '${spec.sttModelType.name} model, which LiteRT does not '
                  'run, and no backend of this release runs one',
      );
    }
    final tokenizerPath = config.tokenizerPath;
    if (tokenizerPath == null) {
      throw StateError(
        'LiteRtSttBackend requires config.tokenizerPath (resolved by core '
        'from the active STT model).',
      );
    }
    // `config.language` reaches here from `getActiveStt(language:)`. It is NOT
    // baked into the profile: it becomes the recognizer's mutable default, so
    // the same recognizer can later be retargeted or overridden per call
    // without reloading the model. The profile keeps its own default (`<|en|>`
    // for whisper), which is what a null here means.
    //
    // Not validated here on purpose — `LiteRtSpeechRecognizer`'s `language`
    // setter owns that, and `create` assigns through it. A copy of the check
    // here would be a second place to keep in sync, and would still not cover
    // the shells' retarget path or a direct `recognizer.language = …`.
    //
    // spec.sttModelType (e.g. SttModelType.moonshine) selects the runtime
    // profile — this backend never hardcodes a model.
    final profile = SttModelProfile.forType(spec.sttModelType);
    // A `.litertlm` container (litert-torch's Whisper export) is checked
    // against the profile and its graph copied once to the app's cache:
    // the bindings STT uses open a model by path only.
    final modelPath = isSttContainerPath(config.modelPath)
        ? await resolveSttModelPath(
            modelPath: config.modelPath,
            tokenizerPath: tokenizerPath,
            profile: profile,
            type: spec.sttModelType,
            cacheDir: await getApplicationCacheDirectory(),
          )
        : config.modelPath;
    return LiteRtSpeechRecognizer.create(
      profile: profile,
      modelPath: modelPath,
      tokenizerPath: tokenizerPath,
      preferredBackend: config.preferredBackend,
      language: config.language,
      onClose: () {},
    );
  }
}

/// Whether [modelPath] names an ORT-GenAI folder's `genai_config.json`, which
/// flutter_edge_ai_onnx installs as the model file of a Whisper folder.
bool _isOrtGenAiFolder(String modelPath) =>
    modelPath.split(RegExp(r'[/\\]')).last == 'genai_config.json';
