// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/src/runtime_errors.dart';

/// The one error table every role maps through (`toGenkitError`).
void main() {
  final cases = <(String, Object, StatusCode)>[
    (
      'NoActiveModelError',
      NoActiveModelError('No active model.'),
      StatusCode.unavailable,
    ),
    // TODO(core 2.9.1): core throws NoActiveModelError for every role; until
    // then these roles' plain StateErrors are matched by their message.
    (
      'no active STT',
      StateError('No active STT model set. Use x.'),
      StatusCode.unavailable,
    ),
    (
      'no active TTS',
      StateError('No active TTS model set. Use x.'),
      StatusCode.unavailable,
    ),
    (
      'no active image generator',
      StateError('No active image generator set. Use x.'),
      StatusCode.unavailable,
    ),
    (
      'no active decision model',
      StateError('No active decision model set. Use x.'),
      StatusCode.unavailable,
    ),
    (
      'BackendInitException',
      BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: PreferredBackend.gpu,
            error: StateError('no GPU'),
            stackTrace: StackTrace.empty,
          ),
        ],
      ),
      StatusCode.unavailable,
    ),
    // m3: a load the engine refused is the app's configuration, which no
    // other branch fixes: it stays local.
    (
      'EmbeddingLoadException',
      const EmbeddingLoadException('load', engine: 'x'),
      StatusCode.failedPrecondition,
    ),
    // m9: no registered provider runs this model here: a capability the
    // device lacks, which a router may take elsewhere.
    (
      'no image generator provider',
      StateError(
        'No image generator provider handles m here; add the engine package.',
      ),
      StatusCode.unimplemented,
    ),
    (
      'no decision model provider',
      StateError('No decision model provider handles m; add one to x.'),
      StatusCode.unimplemented,
    ),
    (
      'UnsupportedError',
      UnsupportedError('not here'),
      StatusCode.unimplemented,
    ),
    (
      'ImageGenUnsupportedException',
      const ImageGenUnsupportedException('no'),
      StatusCode.unimplemented,
    ),
    (
      'UnsupportedEmbeddingCombinationException',
      const UnsupportedEmbeddingCombinationException(
        'one part',
        requested: {EmbeddingModality.text, EmbeddingModality.image},
      ),
      StatusCode.unimplemented,
    ),
    (
      'DeciderUnsupportedException',
      const DeciderUnsupportedException('no'),
      StatusCode.unimplemented,
    ),
    (
      'ImageGenMemoryException',
      const ImageGenMemoryException('4 GB'),
      StatusCode.resourceExhausted,
    ),
    (
      'ContextLimitException',
      const ContextLimitException('long'),
      StatusCode.outOfRange,
    ),
    (
      'EmbeddingInputTooLongException',
      const EmbeddingInputTooLongException('long', maxInputTokens: 2),
      StatusCode.outOfRange,
    ),
    (
      'DeciderInputTooLongException',
      const DeciderInputTooLongException(
        'long',
        maxInputTokens: 2,
        actualTokens: 3,
      ),
      StatusCode.outOfRange,
    ),
    ('ArgumentError', ArgumentError('bad'), StatusCode.invalidArgument),
    (
      'EmbeddingFormatNotSupportedException',
      const EmbeddingFormatNotSupportedException(
        'webp',
        modality: EmbeddingModality.image,
        detected: null,
        accepted: {},
      ),
      StatusCode.invalidArgument,
    ),
    (
      'EmbeddingModalityNotLoadedException',
      const EmbeddingModalityNotLoadedException(
        'images',
        modality: EmbeddingModality.image,
        loaded: {EmbeddingModality.text},
      ),
      StatusCode.failedPrecondition,
    ),
    (
      'DeciderSpaceMismatchException',
      const DeciderSpaceMismatchException('space', expected: 'a', actual: 'b'),
      StatusCode.failedPrecondition,
    ),
    (
      'another StateError',
      StateError('no engine for it'),
      StatusCode.failedPrecondition,
    ),
    (
      'EmbedderClosedException',
      const EmbedderClosedException(),
      StatusCode.aborted,
    ),
    (
      'EmbeddingCancelledException without a Genkit cancel',
      const EmbeddingCancelledException(),
      StatusCode.aborted,
    ),
    (
      'EmbeddingEngineException',
      const EmbeddingEngineException('boom', engine: 'x'),
      StatusCode.internal,
    ),
    (
      'DeciderEngineException',
      const DeciderEngineException('boom'),
      StatusCode.internal,
    ),
    ('ImageGenException', const ImageGenException('boom'), StatusCode.internal),
  ];

  for (final (name, error, status) in cases) {
    test('$name is ${status.name}, with the core error as its cause', () {
      final mapped = toGenkitError(error, StackTrace.empty, 'what');
      expect(mapped, isA<GenkitException>());
      mapped as GenkitException;
      expect(mapped.status, status);
      expect(mapped.cause, same(error));
      expect(mapped.message, startsWith('what: '));
    });
  }

  test(
    'a cancel the Genkit token asked for is Genkit\'s CancelledException',
    () {
      final controller = CancellationController()..cancel('stop');
      for (final error in [
        const EmbeddingCancelledException(),
        const DeciderCancelledException(),
        const ImageGenCancelledException(),
      ]) {
        expect(
          toGenkitError(error, StackTrace.empty, 'w', cancel: controller.token),
          isA<CancelledException>(),
        );
      }
    },
  );

  test('a RangeError is a bug and passes unmapped', () {
    final error = RangeError('index');
    expect(toGenkitError(error, StackTrace.empty, 'w'), same(error));
  });

  test('a GenkitException passes as it is', () {
    final error = GenkitException('x', status: StatusCode.notFound);
    expect(toGenkitError(error, StackTrace.empty, 'w'), same(error));
  });
}
