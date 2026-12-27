// An EngineHost with no native engine behind it, shared by the Engine.create
// suites: it records each engine create and answers the host questions with
// fixed values.
import 'dart:math' show max;

import 'package:litertlm_dart/internal_io.dart';

/// What one engine create was asked for.
typedef EngineCreate = ({
  String modelPath,
  String backend,
  int? maxTokens,
  BenchmarkTokens? benchmarkTokens,
  bool enableVision,
  String visionBackend,
  bool enableAudio,
  String audioBackend,
  bool? enableSpeculativeDecoding,
  int? speculativeDecodingMode,
  double? speculativeDecodingLenience,
  List<String>? selectedSignatures,
  int? loraRank,
  int? audioLoraRank,
  int? numThreads,
  int? activationDataType,
  GpuActivationReason? gpuActivationReason,
  NpuDispatch? npuDispatch,
  int? maxVisionTokensPerImage,
  LiteRtLmLogLevel? nativeLogLevel,
  LiteRtLmLibrary library,
});

/// A host on [abiName] whose engine creates only record what they were
/// asked ([creates]) and mark the client loaded with the library asked for.
class FakeEngineHost extends EngineHost {
  FakeEngineHost({
    this.abiName = 'macos_arm64',
    this.client,
    this.linearState = false,
    this.initializeDelay,
  });

  final String abiName;

  /// The client every create gets; null: a fresh real one.
  final LiteRtLmFfiClient? client;

  /// What [linearAttentionState] answers for every file.
  final bool? linearState;

  /// How long each create takes; null: it completes without yielding.
  final Duration? initializeDelay;

  final creates = <EngineCreate>[];

  /// Thrown by [initializeClient], as a library that does not load is.
  Object? initializeError;

  int _creating = 0;

  /// The most creates that ran at once.
  int mostAtOnce = 0;

  @override
  String get abi => abiName;

  @override
  LiteRtLmFfiClient createClient() => client ?? super.createClient();

  @override
  Future<bool?> linearAttentionState(String path) async => linearState;

  @override
  Future<void> initializeClient(
    LiteRtLmFfiClient client, {
    required String modelPath,
    required String backend,
    required int? maxTokens,
    int? contextWindow,
    required String? cacheDir,
    required bool enableVision,
    required String visionBackend,
    required int maxNumImages,
    required bool enableAudio,
    required String audioBackend,
    required bool? enableSpeculativeDecoding,
    required int? speculativeDecodingMode,
    double? speculativeDecodingLenience,
    List<String>? selectedSignatures,
    int? loraRank,
    int? audioLoraRank,
    required int? numThreads,
    required int? activationDataType,
    required GpuActivationReason? gpuActivationReason,
    required NpuDispatch? npuDispatch,
    required LiteRtLmLogLevel? nativeLogLevel,
    BenchmarkTokens? benchmarkTokens,
    int? maxVisionTokensPerImage,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) async {
    if (initializeError case final e?) throw e;
    // What initialize() records once the library loads.
    client.libraryForTest = library;
    mostAtOnce = max(mostAtOnce, ++_creating);
    if (initializeDelay case final delay?) await Future<void>.delayed(delay);
    _creating--;
    creates.add((
      modelPath: modelPath,
      backend: backend,
      maxTokens: maxTokens,
      benchmarkTokens: benchmarkTokens,
      enableVision: enableVision,
      visionBackend: visionBackend,
      enableAudio: enableAudio,
      audioBackend: audioBackend,
      enableSpeculativeDecoding: enableSpeculativeDecoding,
      speculativeDecodingMode: speculativeDecodingMode,
      speculativeDecodingLenience: speculativeDecodingLenience,
      selectedSignatures: selectedSignatures,
      loraRank: loraRank,
      audioLoraRank: audioLoraRank,
      numThreads: numThreads,
      activationDataType: activationDataType,
      gpuActivationReason: gpuActivationReason,
      npuDispatch: npuDispatch,
      maxVisionTokensPerImage: maxVisionTokensPerImage,
      nativeLogLevel: nativeLogLevel,
      library: library,
    ));
  }
}
