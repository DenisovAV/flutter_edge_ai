/// The active identities of inference, STT and TTS, as 2.8 stores them,
/// without SharedPreferences: the port (`ActiveIdentityPersistence`) and the
/// managers name them; `active_identity_store.dart` reads and writes them.
library;

import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// A model kind whose active identity is persisted across restarts.
///
/// Embedding has its own versioned record (`ActiveEmbeddingIdentityRecord`)
/// and is not listed here.
enum ActiveIdentityKind {
  inference(PreferencesKeys.activeInferenceIdentity, [
    PreferencesKeys.activeInferenceModelType,
    PreferencesKeys.activeInferenceFileType,
    PreferencesKeys.activeInferenceFilename,
    PreferencesKeys.activeInferenceSource,
  ]),
  stt(PreferencesKeys.activeSttIdentity, [
    PreferencesKeys.activeSttFilename,
    PreferencesKeys.activeSttTokenizerFilename,
    PreferencesKeys.activeSttModelType,
    PreferencesKeys.activeSttSource,
    PreferencesKeys.activeSttTokenizerSource,
  ]),
  tts(PreferencesKeys.activeTtsIdentity, [
    PreferencesKeys.activeTtsName,
    PreferencesKeys.activeTtsModelType,
  ]);

  const ActiveIdentityKind(this.key, this.fields);

  /// The key the whole identity is stored under.
  final String key;

  /// The field names, which are also the per-field keys older releases wrote.
  final List<String> fields;
}

/// The fields of [spec]'s active identity, as [ActiveIdentityStore.write]
/// stores them: inference, STT and TTS. Embedding has its own record
/// (`ActiveEmbeddingIdentityRecord`). One copy for every manager and for the
/// manifests, which keep the identity that rebuilds the spec.
Map<String, String> activeIdentityFieldsOf(ModelSpec spec) => switch (spec) {
  InferenceModelSpec() => () {
    final filename = spec.files
        .firstWhere((f) => f.prefsKey == PreferencesKeys.installedModelFileName)
        .filename;
    final lora = spec.files
        .where((f) => f.prefsKey == PreferencesKeys.installedLoraFileName)
        .firstOrNull;
    return {
      PreferencesKeys.activeInferenceModelType: spec.modelType.name,
      PreferencesKeys.activeInferenceFileType: spec.fileType.name,
      PreferencesKeys.activeInferenceFilename: filename,
      PreferencesKeys.activeInferenceSource: spec.modelSource.encode(),
      if (lora != null) ...{
        PreferencesKeys.activeInferenceLoraFilename: lora.filename,
        PreferencesKeys.activeInferenceLoraSource: lora.source.encode(),
      },
    };
  }(),
  SttModelSpec() => {
    PreferencesKeys.activeSttFilename: spec.files
        .firstWhere((f) => f.prefsKey == PreferencesKeys.sttModelFile)
        .filename,
    PreferencesKeys.activeSttTokenizerFilename: spec.files
        .firstWhere((f) => f.prefsKey == PreferencesKeys.sttTokenizerFile)
        .filename,
    PreferencesKeys.activeSttModelType: spec.sttModelType.name,
    PreferencesKeys.activeSttSource: spec.modelSource.encode(),
    PreferencesKeys.activeSttTokenizerSource: spec.tokenizerSource.encode(),
  },
  TtsModelSpec() => {
    PreferencesKeys.activeTtsName: spec.name,
    PreferencesKeys.activeTtsModelType: spec.ttsModelType.name,
  },
  _ => throw ArgumentError.value(
    spec,
    'spec',
    'has no active identity of this form (${spec.runtimeType})',
  ),
};
