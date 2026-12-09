// What the ONNX engine says once per isolate about a request it cannot apply
// (src-only; web-safe: no dart:io).

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';

bool _activationDataTypeNoted = false;

/// Says once, with `print` (edgeAiLog is silent in release, where it gets
/// reported), that [requested] does nothing here: an ONNX GenAI model runs
/// in the precision it was exported in, on every provider and on the web.
void noteOnnxActivationDataType(ActivationDataType? requested) {
  if (requested == null || _activationDataTypeNoted) return;
  _activationDataTypeNoted = true;
  // ignore: avoid_print
  print(
    '[flutter_edge_ai] WARNING: [OnnxEngine] activationDataType '
    '(${requested.name}) has no effect: an ONNX model runs in the precision '
    'it was exported in. Pick the export of the precision you want. Shown '
    'once.',
  );
}

/// Lets a test see the note again.
@visibleForTesting
void debugResetOnnxRuntimeNotes() => _activationDataTypeNoted = false;
