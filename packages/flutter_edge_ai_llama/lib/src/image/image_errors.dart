// Core's image generation role is experimental and may change in a minor
// release; its use draws the experimental_member_use warning.
// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/engine.dart'
    show
        ImageGenException,
        ImageGenMemoryException,
        ImageGenUnsupportedException;
import 'package:llamadart/llamadart.dart' as llama;

/// [error] from llamadart as the image generation errors core documents:
/// an [ArgumentError] for a request out of llamadart's bounds, an
/// [ImageGenMemoryException] for its memory refusal, an
/// [ImageGenUnsupportedException] for what does not run here (the runtime
/// not bundled, a CPU it refuses, a device it does not have), and an
/// [ImageGenException] for the rest, a `LlamaStateException` included (also
/// "another load or generation is running"). A cancel is not an error here:
/// it is read from the task's completion state. Anything that is not a
/// llamadart error is returned as is.
Object imageGenError(Object error) => switch (error) {
  llama.LlamaImageMemoryException() => ImageGenMemoryException(
    error.message,
    requiredBytes: error.requiredBytes,
    availableBytes: error.availableBytes,
    cause: error,
  ),
  llama.LlamaImageGenerationException(:final message) ||
  llama.LlamaArgumentException(:final message) => ArgumentError(message),
  llama.LlamaUnsupportedException() => ImageGenUnsupportedException(
    error.message,
    cause: error,
  ),
  llama.LlamaException() => ImageGenException(error.message, cause: error),
  _ => error,
};
