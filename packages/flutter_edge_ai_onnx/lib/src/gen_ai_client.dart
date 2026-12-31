// The runtime side's ORT-GenAI client (`ffi/gen_ai_client.dart`) with core's
// types: what the adapter, the public library and the tests use. Everything
// it does not redeclare is the runtime side's own.

import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart'
    show JsonSchemaResponseFormat, TurnEnd, TurnMetrics;
import 'package:meta/meta.dart';

import 'core_types.dart';
import 'ffi/gen_ai_client.dart' as runtime;
import 'runtime_log_binding.dart';

export 'ffi/gen_ai_client.dart'
    hide GenAiFfiClient, genAiGuidanceSchema, startGenAiTurn;

/// Main-isolate handle to the ORT-GenAI worker: spawns the isolate, performs
/// the load handshake, and multiplexes concurrent requests by id. Native
/// handles live only in the worker.
///
/// A prompt that does not fit the context window fails [generate]'s stream
/// with core's `ContextLimitException`.
class GenAiFfiClient extends runtime.GenAiFfiClient {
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
