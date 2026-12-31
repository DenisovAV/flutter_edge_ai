// Ties the runtime side's log (`runtime/runtime_log.dart`) to core, on the
// isolate this runs on. A worker the runtime spawns logs through the default
// sink at the level it was handed.

import 'package:flutter_edge_ai/engine.dart'
    show EdgeAiLogLevel, edgeAiLog, edgeAiLogLevel;

import 'runtime/runtime_log.dart';

void _edgeAiLogSink(String message, {bool verbose = false}) => edgeAiLog(
  message,
  level: verbose ? EdgeAiLogLevel.verbose : EdgeAiLogLevel.info,
);

RuntimeLogLevel _coreLevel() => switch (edgeAiLogLevel) {
  EdgeAiLogLevel.none => RuntimeLogLevel.none,
  EdgeAiLogLevel.info => RuntimeLogLevel.info,
  EdgeAiLogLevel.verbose => RuntimeLogLevel.verbose,
};

/// Points this isolate's runtime log at core's `edgeAiLog` and
/// `edgeAiLogLevel`. Idempotent.
void bindRuntimeLogToCore() {
  runtimeLogSink = _edgeAiLogSink;
  runtimeLogLevelSource = _coreLevel;
}
