// The runtime side's ORT-GenAI client (`ffi/gen_ai_client.dart`) with core's
// types: what the adapter, the public library and the tests use. What it does
// not redeclare is named in the export below, so a new function of the runtime
// side that returns one of its own types does not reach the adapter unmapped.

import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart'
    show JsonSchemaResponseFormat, TurnEnd, TurnMetrics;
import 'package:meta/meta.dart';

import 'core_types.dart';
import 'ffi/gen_ai_client.dart' as runtime;
import 'runtime_log_binding.dart';

export 'ffi/gen_ai_client.dart'
    show
        GenAiClient,
        GenAiGenerationStats,
        GenAiTurn,
        acquireGenAiAdapter,
        debugVerifiedGuidanceAbis,
        genAiArchiveHasGuidance,
        genAiContextTokens,
        genAiLibsDirEnvVar,
        guidanceRefusalOf,
        loadGenAiModel,
        promptFits,
        unexpectedExitOf;

/// Main-isolate handle to the ORT-GenAI worker: spawns the isolate, performs
/// the load handshake, and multiplexes concurrent requests by id. Native
/// handles live only in the worker.
///
/// A prompt that does not fit the context window fails [generate]'s stream
/// with core's `ContextLimitException`.
class GenAiFfiClient extends runtime.GenAiFfiClient {
  /// [workerEntry] is the worker isolate's entry point: tests pass a fake
  /// that runs the real worker loop with no native library. Never set it in
  /// an app. [slowLoadNotice] and [slowCloseNotice] are how long a load or a
  /// close runs before one line says that it is still running.
  GenAiFfiClient({
    @visibleForTesting super.workerEntry,
    @visibleForTesting super.slowLoadNotice,
    @visibleForTesting super.slowCloseNotice,
  }) {
    bindRuntimeLogToCore();
  }

  @override
  Stream<String> generate(runtime.GenAiTurn turn) =>
      withCoreErrors(super.generate(turn));
}

/// The runtime side's `startGenAiTurn`, reporting in core's types.
({
  Stream<String> text,
  Future<TurnEnd>? end,
  Future<TurnMetrics?>? metrics,
  Future<int?>? imagesHeld,
})
startGenAiTurn(
  runtime.GenAiClient client,
  runtime.GenAiTurn turn, {
  String? guidance,
  List<Map<String, Object>>? seedHistory,
  List<Uint8List> images = const [],
  List<Uint8List> audios = const [],
}) {
  final started = runtime.startGenAiTurn(
    client,
    turn,
    guidance: guidance,
    seedHistory: seedHistory,
    images: images,
    audios: audios,
  );
  return (
    text: withCoreErrors(started.text),
    end: started.end?.then((end) => end.core),
    metrics: started.metrics?.then((metrics) => metrics?.core),
    imagesHeld: started.imagesHeld,
  );
}

/// The runtime side's `genAiGuidanceSchema` of [format]'s schema.
String genAiGuidanceSchema(JsonSchemaResponseFormat format) =>
    runtime.genAiGuidanceSchema(format.schema);
