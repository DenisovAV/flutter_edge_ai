package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

/**
 * The session refused the input: what the context window had left was smaller
 * than the turn's input, so nothing of it was generated.
 *
 * MediaPipe reports this as `OUT_OF_RANGE` ("Input is too long for the model to
 * process"), or not at all: whether the async call throws or the turn simply
 * settles with no text is a race inside the graph. [MediaPipeSession] turns
 * both into this one type, after putting the session back to what it held
 * before the turn, so the platform layer can report it to Dart as a context
 * limit rather than as a plain generation error.
 */
internal class ContextOverflowException(
  message: String,
  cause: Throwable? = null,
) : IllegalStateException(message, cause)
