import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;

import 'executortorch_channel.dart';
import 'executortorch_model.dart';

/// Registers ExecuTorch (`.pte`) inference with Flutter Edge AI on Android.
///
/// Models are selected by the declared [edge.ModelFileType.pte] type — Meta's
/// published Llama 3.2 1B/3B ExecuTorch exports and any other text program.
/// The ExecuTorch Android runtime itself is the consuming app's Gradle
/// dependency (the AAR's licence terms differ from this package's, and its
/// version moves with the models an app ships); see the package README.
final class ExecuTorchEngineProvider implements InferenceEngineProvider {
  /// Creates a provider; [platform] is injectable for tests.
  const ExecuTorchEngineProvider({ExecuTorchPlatform? platform})
    : _platformOverride = platform;

  final ExecuTorchPlatform? _platformOverride;

  @override
  String get name => 'ExecuTorch (.pte)';
  @override
  int get priority => 0;
  @override
  bool canHandle(edge.InferenceModelSpec spec) =>
      spec.fileType == edge.ModelFileType.pte;

  @override
  Future<edge.InferenceModel> createModel(
    edge.InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    if (!canHandle(spec)) {
      throw UnsupportedError('Declare the model as ModelFileType.pte.');
    }
    if (kIsWeb) {
      throw UnsupportedError(
        'ExecuTorch inference runs on Android only; there is no web runtime.',
      );
    }
    if (config.maxTokens <= 0) {
      throw ArgumentError('A positive context size is required.');
    }
    if (config.maxTokens < 128) {
      throw ArgumentError(
        'The rendered Llama 3 template needs at least 128 context tokens.',
      );
    }
    if (config.activationDataType != null ||
        config.enableSpeculativeDecoding == true ||
        (config.loraRanks?.isNotEmpty ?? false)) {
      throw UnsupportedError(
        'LiteRT activation/MTP and LoRA-rank controls do not map to this '
        'ExecuTorch connector.',
      );
    }
    if (config.supportImage || config.supportAudio) {
      throw UnsupportedError(
        'The published text .pte exports have no vision or audio encoder; '
        'declare the model without supportImage/supportAudio.',
      );
    }
    if (config.preferredVisionBackend != null ||
        config.preferredAudioBackend != null) {
      throw UnsupportedError(
        'This connector has no separate encoder backend selectors.',
      );
    }
    if (spec.loraSource != null) {
      throw UnsupportedError(
        'This connector does not wire LoRA adapters; ExecuTorch exports with '
        'merged weights only.',
      );
    }
    final modelPath = config.modelPath;
    if (modelPath.isEmpty) {
      throw ArgumentError(
        'A resolved local .pte path is required (core installs the model '
        'before createModel).',
      );
    }
    if (!modelPath.endsWith('.pte')) {
      throw ArgumentError(
        'The resolved model file must be a .pte program; got $modelPath.',
      );
    }
    final platform = _platformOverride ?? methodChannelExecuTorchPlatform;
    final backend = switch (config.preferredBackend) {
      edge.PreferredBackend.cpu => ExecuTorchBackend.xnnpack,
      edge.PreferredBackend.gpu => ExecuTorchBackend.vulkan,
      edge.PreferredBackend.npu => ExecuTorchBackend.qnn,
      null => ExecuTorchBackend.xnnpack,
    };
    final ExecuTorchLoadReport report;
    try {
      report = await platform.load(
        modelPath: modelPath,
        tokenizerPath: config.artifactPaths?.values.whereType<String>().firstWhere(
          (path) => path.endsWith('.bin') || path.endsWith('.model'),
          orElse: () => '',
        ).nullIfEmpty,
        backend: backend,
      );
    } on MissingPluginException {
      throw UnsupportedError(
        'The flutter_edge_ai_executortorch Android plugin is not in this '
        'build: ExecuTorch runs on Android only.',
      );
    }
    return ExecuTorchInferenceModel(
      platform: platform,
      report: report,
      maxTokens: config.maxTokens,
      activeBackend: _resolveActiveBackend(report.backend),
      modelType: spec.modelType,
      maxConcurrentSessions: config.maxConcurrentSessions,
    );
  }

  /// The backend the plugin actually honoured, for `activeBackend`: a
  /// fallback to XNNPACK (the runtime's always-present default) is reported
  /// as cpu, so a benchmark never attributes XNNPACK numbers to the NPU.
  edge.PreferredBackend? _resolveActiveBackend(String wireName) {
    final chosen = ExecuTorchBackend.fromWireName(wireName);
    return switch (chosen) {
      ExecuTorchBackend.xnnpack => edge.PreferredBackend.cpu,
      ExecuTorchBackend.vulkan => edge.PreferredBackend.gpu,
      ExecuTorchBackend.qnn => edge.PreferredBackend.npu,
    };
  }
}

extension on String? {
  String? get nullIfEmpty => this == null || this!.isEmpty ? null : this;
}
