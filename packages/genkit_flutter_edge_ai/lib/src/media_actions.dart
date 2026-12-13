// The image generation API is experimental in flutter_edge_ai.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';
import 'package:http/http.dart' as http;

import 'converters/png.dart';
import 'converters/request_converter.dart';
import 'converters/wav.dart';
import 'flutter_edge_ai_options.dart';
import 'options_parse.dart';
import 'role_queue.dart';
import 'runtime_errors.dart';

/// What `flutter-edge-ai/image-generator` advertises: text in, images out
/// (googleAI's image-model profile).
const Map<String, dynamic> kImageGeneratorSupports = {
  'multiturn': false,
  'media': false,
  'tools': false,
  'toolChoice': false,
  'systemRole': false,
  'constrained': false,
  'output': ['media'],
};

/// What `flutter-edge-ai/speech-to-text` advertises: audio in, text out.
const Map<String, dynamic> kSpeechToTextSupports = {
  'multiturn': false,
  'media': true,
  'tools': false,
  'toolChoice': false,
  'systemRole': false,
  'constrained': false,
  'output': ['text'],
};

/// What `flutter-edge-ai/text-to-speech` advertises: text in, audio out
/// (googleAI's TTS profile).
const Map<String, dynamic> kTextToSpeechSupports = {
  'multiturn': false,
  'media': false,
  'tools': false,
  'toolChoice': false,
  'systemRole': false,
  'constrained': false,
  'output': ['media'],
};

/// The one user message of a single-turn media request, or
/// INVALID_ARGUMENT: [role] takes no history, no system message, no tools
/// and no output schema.
Message _singleUserMessage(ModelRequest request, String role) {
  void refuse(String why) => throw GenkitException(
    'The $role takes one user message; $why.',
    status: StatusCode.invalidArgument,
  );
  if (request.tools?.isNotEmpty ?? false) refuse('it takes no tools');
  if (request.output?.schema != null) refuse('it takes no output schema');
  if (request.messages.length != 1) {
    refuse('this request has ${request.messages.length} messages');
  }
  final message = request.messages.single;
  if (message.role != Role.user) {
    refuse('this request has a ${message.role.value} message');
  }
  return message;
}

/// The text of [message], its text parts joined by newlines, or
/// INVALID_ARGUMENT when it has another part or no text.
String _textOnly(Message message, String role) {
  final text = StringBuffer();
  for (final part in message.content) {
    if (!part.isText) {
      throw GenkitException(
        'The $role takes text only.',
        status: StatusCode.invalidArgument,
      );
    }
    if (text.isNotEmpty) text.write('\n');
    text.write(part.text);
  }
  if (text.toString().trim().isEmpty) {
    throw GenkitException(
      'The $role needs text.',
      status: StatusCode.invalidArgument,
    );
  }
  return text.toString();
}

/// A chunk the caller could not take: the request fails with [error], as it
/// is, not mapped to a model status (it is the caller's failure).
final class _DeliveryFailure implements Exception {
  _DeliveryFailure(this.error, this.stack);

  final Object error;
  final StackTrace stack;

  Never rethrowOriginal() => Error.throwWithStackTrace(error, stack);
}

/// Says a failure the request cannot report any more; `print`, as a release
/// build drops debug logs.
void _warn(String what, Object error) {
  // ignore: avoid_print
  print('[genkit_flutter_edge_ai] WARNING: $what: $error');
}

/// A blocking call that cannot be interrupted (transcribe, synthesize): a
/// Genkit cancel drops its result.
Future<T> _dropOnCancel<T>(CancellationToken? cancel, Future<T> call) async {
  if (cancel == null) return call;
  final done = Completer<T>();
  final detach = cancel.onCancel(() {
    if (!done.isCompleted) {
      done.completeError(
        CancelledException(reason: cancel.reason, token: cancel),
      );
    }
  });
  call.then(
    (value) {
      if (!done.isCompleted) done.complete(value);
    },
    onError: (Object e, StackTrace s) {
      if (!done.isCompleted) done.completeError(e, s);
    },
  );
  try {
    return await done.future;
  } finally {
    detach();
  }
}

/// Creates `flutter-edge-ai/image-generator` over the generator [loader]
/// returns (experimental, as core's image generation is).
///
/// The user text becomes a `TextToImageRequest` with the request's
/// [FlutterEdgeAiImageOptions]; the reply holds one `image/png` media part
/// per image. Streamed, each `ImageGenerationProgress` goes out as a chunk
/// with no content and `custom: {progress: {phase, step, steps}}`. A Genkit
/// cancel cancels the generation.
Model<FlutterEdgeAiImageOptions> createImageGeneratorModel({
  required String name,
  required ModelLoader<gemma.ImageGenerator> loader,
  RoleQueue? queue,
}) {
  final roleQueue = queue ?? RoleQueue();
  return Model<FlutterEdgeAiImageOptions>(
    name: name,
    customOptions: FlutterEdgeAiImageOptions.$schema,
    metadata: {
      'model': {'supports': kImageGeneratorSupports, 'stage': 'experimental'},
    },
    fn: (request, context) async {
      final cancel = context.cancel;
      cancel?.throwIfCancelled();
      final options = await parseOptions(
        request.config,
        FlutterEdgeAiImageOptions.$schema,
        FlutterEdgeAiImageOptions.fromJson,
        what: 'image options',
      );
      final prompt = _textOnly(
        _singleUserMessage(request, 'image generator'),
        'image generator',
      );
      final gemma.TextToImageRequest imageRequest;
      try {
        imageRequest = gemma.TextToImageRequest(
          prompt: prompt,
          negativePrompt: options?.negativePrompt,
          width: options?.width,
          height: options?.height,
          steps: options?.steps,
          guidanceScale: options?.guidanceScale,
          seed: options?.seed,
          count: options?.count,
        );
      } on ArgumentError catch (e) {
        throw GenkitException(
          'Invalid image request: $e',
          status: StatusCode.invalidArgument,
        );
      }

      return roleQueue.run(cancel, () async {
        final stopwatch = Stopwatch()..start();
        var progressSent = false;
        _DeliveryFailure? delivery;
        final List<gemma.GeneratedImage> images;
        try {
          images = await withRuntimeErrors(
            'The on-device image generator failed',
            () => runOnLoaded(
              loader,
              'Could not load the on-device image generator',
              (generator) async {
                final task = generator.generate(imageRequest);
                void cancelTask(String why) => unawaited(
                  task.cancel().catchError((Object e) => _warn(why, e)),
                );
                final detach = cancel?.onCancel(
                  () => cancelTask('cancelling an image generation failed'),
                );
                final progress = task.progress.listen(
                  (p) {
                    if (!context.streamingRequested || delivery != null) {
                      return;
                    }
                    try {
                      context.sendChunk(
                        ModelResponseChunk(
                          role: Role.model,
                          content: const [],
                          custom: {
                            'progress': {
                              'phase': p.phase.name,
                              'step': p.step,
                              'steps': p.steps,
                            },
                          },
                        ),
                      );
                      progressSent = true;
                    } catch (e, st) {
                      // The caller stopped taking chunks: the generation
                      // is of no use any more.
                      delivery = _DeliveryFailure(e, st);
                      cancelTask('cancelling an image generation failed');
                    }
                  },
                  // Core puts a failed generation's error on the progress
                  // stream and on its result; the result reports it.
                  onError: (Object _) {},
                );
                try {
                  final images = await task.result;
                  if (delivery case final failure?) throw failure;
                  return images;
                } catch (_) {
                  if (delivery case final failure?) throw failure;
                  rethrow;
                } finally {
                  detach?.call();
                  unawaited(progress.cancel());
                }
              },
              cancel: cancel,
              sentOutput: () => progressSent,
            ),
            cancel: cancel,
          );
        } on _DeliveryFailure catch (failure) {
          failure.rethrowOriginal();
        }
        cancel?.throwIfCancelled();
        final parts = <Part>[];
        for (final image in images) {
          final png = await encodePng(image);
          // Encoding a large image takes a while: a cancel meanwhile drops
          // the result.
          cancel?.throwIfCancelled();
          parts.add(
            MediaPart(
              media: Media(
                url: 'data:image/png;base64,${base64Encode(png)}',
                contentType: 'image/png',
              ),
            ),
          );
        }
        return ModelResponse(
          message: Message(role: Role.model, content: parts),
          finishReason: FinishReason.stop,
          latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
          usage: GenerationUsage(
            inputCharacters: prompt.length,
            outputImages: images.length,
            custom: {
              'seeds': [for (final image in images) image.seed],
              'elapsedMs': [
                for (final image in images) image.elapsed.inMilliseconds,
              ],
              if (images.isNotEmpty) 'backend': images.first.backend.name,
            },
          ),
        );
      });
    },
  );
}

/// Creates `flutter-edge-ai/speech-to-text` over the recognizer [loader]
/// returns.
///
/// The request is one user message with exactly one audio part: a WAV file
/// of 16-bit PCM, mono, 16 kHz (`WAVE_FORMAT_EXTENSIBLE` PCM included), or
/// `audio/L16;rate=16000` (headerless, little-endian as Gemini's own
/// `audio/L16`; `endianness=big` for RFC 2586's network order). The
/// plugin does not resample; anything else is INVALID_ARGUMENT. The reply is
/// the transcript as one text part. A Genkit cancel drops the result (core
/// cannot stop a transcription).
Model<FlutterEdgeAiSttOptions> createSpeechToTextModel({
  required String name,
  required ModelLoader<gemma.SpeechRecognizer> loader,
  RoleQueue? queue,
  http.Client? httpClient,
}) {
  final roleQueue = queue ?? RoleQueue();
  return Model<FlutterEdgeAiSttOptions>(
    name: name,
    customOptions: FlutterEdgeAiSttOptions.$schema,
    metadata: {
      'model': {'supports': kSpeechToTextSupports},
    },
    fn: (request, context) async {
      final cancel = context.cancel;
      cancel?.throwIfCancelled();
      final options = await parseOptions(
        request.config,
        FlutterEdgeAiSttOptions.$schema,
        FlutterEdgeAiSttOptions.fromJson,
        what: 'speech-to-text options',
      );
      final message = _singleUserMessage(request, 'speech-to-text model');
      if (message.content.length != 1 || !message.content.single.isMedia) {
        throw GenkitException(
          'The speech-to-text model takes one audio part and nothing else.',
          status: StatusCode.invalidArgument,
        );
      }
      final downloads = MediaDownloads(client: httpClient, cancel: cancel);
      final LoadedMedia loaded;
      try {
        loaded = await loadMedia(message.content.single.media!, downloads);
      } finally {
        downloads.close();
      }
      final pcm = pcm16kMonoOf(loaded);

      return runHoldingRole(roleQueue, cancel, (hold) async {
        final stopwatch = Stopwatch()..start();
        final text = await withRuntimeErrors(
          'The on-device speech-to-text model failed',
          () => runOnLoaded(
            loader,
            'Could not load the on-device speech-to-text model',
            (recognizer) => _dropOnCancel(
              cancel,
              hold(recognizer.transcribe(pcm, language: options?.language)),
            ),
            cancel: cancel,
          ),
          cancel: cancel,
        );
        return ModelResponse(
          message: Message(
            role: Role.model,
            content: [TextPart(text: text)],
          ),
          finishReason: FinishReason.stop,
          latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
          usage: GenerationUsage(
            inputAudioFiles: 1,
            outputCharacters: text.length,
          ),
        );
      });
    },
  );
}

/// [loaded]'s 16 kHz mono 16-bit PCM, or INVALID_ARGUMENT naming the format
/// speech-to-text takes.
Uint8List pcm16kMonoOf(LoadedMedia loaded) {
  const expected =
      'Speech-to-text takes a WAV file of 16-bit PCM, mono, 16 kHz, or '
      'audio/L16;rate=16000 (headerless 16-bit PCM, mono); resample the '
      'audio first';
  Never refuse(String what) => throw GenkitException(
    '$expected. This audio is $what.',
    status: StatusCode.invalidArgument,
  );
  final declared = loaded.declaredType;
  if (declared != null && declared.startsWith('audio/l16')) {
    final params = <String, String>{
      for (final param in declared.split(';').skip(1))
        if (param.contains('='))
          param.split('=').first.trim(): param.split('=').last.trim(),
    };
    if (params['rate'] != '16000') refuse('at rate ${params['rate']}');
    if ((params['channels'] ?? '1') != '1') {
      refuse('in ${params['channels']} channels');
    }
    if (loaded.bytes.lengthInBytes.isOdd) refuse('an odd number of bytes');
    // Little-endian, as Gemini's own audio/L16 is; RFC 2586's network order
    // (big-endian) is taken when the type says `endianness=big`.
    final endianness = params['endianness']?.toLowerCase() ?? 'little';
    if (endianness != 'little' && endianness != 'big') {
      refuse('of endianness ${params['endianness']} (little or big)');
    }
    if (endianness == 'big') {
      final swapped = Uint8List(loaded.bytes.length);
      for (var i = 0; i < swapped.length; i += 2) {
        swapped[i] = loaded.bytes[i + 1];
        swapped[i + 1] = loaded.bytes[i];
      }
      return swapped;
    }
    return loaded.bytes;
  }
  final wav = readWav(loaded.bytes);
  if (wav == null) refuse(declared ?? 'not WAV or audio/L16');
  if (wav.format != 1 || wav.bitsPerSample != 16) {
    refuse('WAV format ${wav.format}, ${wav.bitsPerSample}-bit');
  }
  if (wav.channels != 1) refuse('WAV in ${wav.channels} channels');
  if (wav.sampleRate != 16000) refuse('WAV at ${wav.sampleRate} Hz');
  if (wav.pcm.lengthInBytes.isOdd) refuse('WAV data of an odd length');
  return wav.pcm;
}

/// Creates `flutter-edge-ai/text-to-speech` over the synthesizer [loader]
/// returns. The language and voice are the loader's
/// (`getActiveTts(language:)`), so it takes no options.
///
/// The user text becomes one `audio/wav` media part. Streamed, a
/// synthesizer that streams sends each chunk as `audio/L16` (headerless
/// 16-bit mono at its sample rate) with `custom: {index}`, and the reply
/// still holds the whole WAV; one that does not stream sends the WAV as one
/// chunk. A Genkit cancel stops a stream and drops a blocking result.
Model<dynamic> createTextToSpeechModel({
  required String name,
  required ModelLoader<gemma.SpeechSynthesizer> loader,
  RoleQueue? queue,
}) {
  final roleQueue = queue ?? RoleQueue();
  return Model<dynamic>(
    name: name,
    metadata: {
      'model': {'supports': kTextToSpeechSupports},
    },
    fn: (request, context) async {
      final cancel = context.cancel;
      cancel?.throwIfCancelled();
      if (request.config?.isNotEmpty ?? false) {
        throw GenkitException(
          'The text-to-speech model takes no options; set the language in '
          'its loader: getActiveTts(language:).',
          status: StatusCode.invalidArgument,
        );
      }
      final text = _textOnly(
        _singleUserMessage(request, 'text-to-speech model'),
        'text-to-speech model',
      );

      return runHoldingRole(roleQueue, cancel, (hold) async {
        final stopwatch = Stopwatch()..start();
        final sent = _Sent();
        final Uint8List pcm;
        final int sampleRate;
        final bool streamed;
        try {
          (pcm, sampleRate, streamed) = await withRuntimeErrors(
            'The on-device text-to-speech model failed',
            () => runOnLoaded(
              loader,
              'Could not load the on-device text-to-speech model',
              (synthesizer) async {
                if (context.streamingRequested &&
                    synthesizer.supportsStreaming) {
                  final (pcm, rate) = await _streamSpeech(
                    synthesizer,
                    text,
                    context,
                    sent,
                  );
                  return (pcm, rate, true);
                }
                final pcm = await _dropOnCancel(
                  cancel,
                  hold(synthesizer.synthesize(text)),
                );
                return (pcm, synthesizer.sampleRate, false);
              },
              cancel: cancel,
              sentOutput: () => sent.any,
            ),
            cancel: cancel,
          );
        } on _DeliveryFailure catch (failure) {
          failure.rethrowOriginal();
        }
        cancel?.throwIfCancelled();
        final wavBytes = pcm16ToWav(pcm, sampleRate);
        final wav = MediaPart(
          media: Media(
            url: 'data:audio/wav;base64,${base64Encode(wavBytes)}',
            contentType: 'audio/wav',
          ),
        );
        if (context.streamingRequested && !streamed) {
          // A synthesizer that does not stream: the whole WAV, once.
          context.sendChunk(
            ModelResponseChunk(role: Role.model, index: 0, content: [wav]),
          );
        }
        return ModelResponse(
          message: Message(role: Role.model, content: [wav]),
          finishReason: FinishReason.stop,
          latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
          usage: GenerationUsage(
            inputCharacters: text.length,
            outputAudioFiles: 1,
          ),
        );
      });
    },
  );
}

/// Whether a chunk of a request reached the caller.
final class _Sent {
  bool any = false;
}

/// Streams [text] through [synthesizer], each chunk sent as `audio/L16`,
/// and returns the joined PCM with its rate. A Genkit cancel stops the
/// stream and completes once its cancel has landed, so the role is not
/// released while the synthesizer still streams. A chunk the caller cannot
/// take stops the stream and fails the request with that error
/// ([_DeliveryFailure]).
Future<(Uint8List, int)> _streamSpeech(
  gemma.SpeechSynthesizer synthesizer,
  String text,
  ActionFnArg<ModelResponseChunk, ModelRequest, void> context,
  _Sent sent,
) async {
  final cancel = context.cancel;
  final pcm = BytesBuilder(copy: false);
  var sampleRate = synthesizer.sampleRate;
  final done = Completer<void>();
  late final StreamSubscription<gemma.SpeechChunk> subscription;

  /// Stops the stream and fails with [error] once the stop has landed.
  void stopWith(Object error, StackTrace stack) {
    if (done.isCompleted) return;
    withinRoleHoldLimit(subscription.cancel(), 'a speech stream did not stop')
        .then(
          (_) {},
          onError: (Object e) => _warn('stopping a speech stream failed', e),
        )
        .whenComplete(() {
          if (!done.isCompleted) done.completeError(error, stack);
        });
  }

  subscription = synthesizer
      .synthesizeStream(text)
      .listen(
        (chunk) {
          if (done.isCompleted) return;
          sampleRate = chunk.sampleRate;
          pcm.add(chunk.pcm);
          final type = 'audio/L16;rate=${chunk.sampleRate};channels=1';
          try {
            context.sendChunk(
              ModelResponseChunk(
                role: Role.model,
                index: 0,
                content: [
                  MediaPart(
                    media: Media(
                      url: 'data:$type;base64,${base64Encode(chunk.pcm)}',
                      contentType: type,
                    ),
                  ),
                ],
                custom: {'index': chunk.index},
              ),
            );
            sent.any = true;
          } catch (e, st) {
            subscription.pause();
            stopWith(_DeliveryFailure(e, st), st);
          }
        },
        onError: (Object e, StackTrace s) {
          if (!done.isCompleted) done.completeError(e, s);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
  final detach = cancel?.onCancel(
    () => stopWith(
      CancelledException(reason: cancel.reason, token: cancel),
      StackTrace.current,
    ),
  );
  try {
    await done.future;
  } finally {
    detach?.call();
  }
  return (pcm.takeBytes(), sampleRate);
}
