// LiteRT-LM's low-level Session API (Engine.createSession, Session.kt,
// Session.swift) under Kotlin's names: input prefilled and decoded directly,
// without a conversation's history or tool calls. Not offered: runDecodeStream,
// runTextScoring (Engine.scoreTargets scores targets), getBenchmarkInfo and
// isAlive. No dart:ffi, no dart:io: the same
// class on every platform, over a SessionHandle (natively the C API's
// session, on the web `@litert-lm/core`'s).

import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart' show immutable;

import 'backend.dart' show SpeculativeDecodingConfig;
import 'config.dart' show LoraConfig, SamplerConfig;

/// A session's setup: Kotlin's `SessionConfig` (Config.kt). Swift's has flat
/// `loraPath` and `audioLoraPath` fields instead of [loraConfig].
@immutable
final class SessionConfig {
  SessionConfig({
    this.samplerConfig,
    this.loraConfig,
    this.speculativeDecoding,
    this.maxOutputTokens,
    this.applyPromptTemplate,
  }) {
    if (maxOutputTokens case final max? when max < 1) {
      throw ArgumentError.value(max, 'maxOutputTokens', 'must be 1 or more');
    }
  }

  /// The sampler; null takes the model file's, field by field, then 0.8 /
  /// 40 / 0.95 / seed 1, as a conversation's does.
  final SamplerConfig? samplerConfig;

  /// The session's LoRA adapters, checked as a conversation's are. Refused
  /// on the web.
  final LoraConfig? loraConfig;

  /// Speculative decoding for this session; a field left null inherits the
  /// engine's. Refused on the web.
  final SpeculativeDecodingConfig? speculativeDecoding;

  /// Maximum output tokens per decode response; null uses the model/engine
  /// default. Must be 1 or more.
  final int? maxOutputTokens;

  /// Whether the session puts the turn markers the bundle declares around its
  /// input ([InputData.text]); null uses the runtime default, true.
  final bool? applyPromptTemplate;
}

/// One input of a session's prefill: Kotlin's `InputData` (Session.kt).
@immutable
sealed class InputData {
  const InputData._();

  /// Text. LiteRT-LM puts the turn markers the bundle declares
  /// (`LlmMetadata.prompt_templates`) around a turn's input, unless
  /// [SessionConfig.applyPromptTemplate] is false. A bundle with only a Jinja
  /// template, which a session never renders, declares none: write the markers
  /// into the text (Gemma 4 E2B answers nothing without them).
  const factory InputData.text(String text) = TextInputData;

  /// An encoded image (PNG, JPEG). LiteRT-LM 0.20.0 refuses it in a session
  /// ("Image must be preprocessed before being used in SessionAdvanced"), so
  /// [Session] refuses it before native with that reason.
  factory InputData.image(Uint8List bytes) = ImageInputData;

  /// Encoded audio (WAV). Refused in a session as [InputData.image] is
  /// ("Audio must be preprocessed …").
  factory InputData.audio(Uint8List bytes) = AudioInputData;
}

/// [InputData.text].
final class TextInputData extends InputData {
  const TextInputData(this.text) : super._();
  final String text;
}

/// [InputData.image].
final class ImageInputData extends InputData {
  ImageInputData(Uint8List bytes)
    : bytes = Uint8List.fromList(bytes),
      super._();
  final Uint8List bytes;
}

/// [InputData.audio].
final class AudioInputData extends InputData {
  AudioInputData(Uint8List bytes)
    : bytes = Uint8List.fromList(bytes),
      super._();
  final Uint8List bytes;
}

/// What a [Session] drives: natively the C API's `LiteRtLmSession`, on the
/// web `@litert-lm/core`'s `Session`. Internal.
abstract interface class SessionHandle {
  Future<void> runPrefill(List<InputData> inputs);
  Future<String> runDecode();
  Future<String> generateContent(List<InputData> inputs);
  Stream<String> generateContentStream(List<InputData> inputs);
  void cancelProcess();
  Future<SessionHandle> clone();
  Future<void> close();
}

/// A low-level session of an engine, made by `Engine.createSession`: Kotlin's
/// `Session` without `runDecodeStream`, `runTextScoring`, `getBenchmarkInfo`
/// and `isAlive`. Input goes in with [runPrefill], the model's
/// continuation comes out of [runDecode]; [generateContent] does both. Each
/// session has its own context; calls of every session and conversation of
/// the engine run one at a time.
///
/// Natively each call is the C API's (`litert_lm_session_run_prefill`,
/// `_run_decode`, `_generate_content`, `_generate_content_stream`,
/// `_cancel_process`, `_clone`), run off the calling isolate. LiteRT-LM 0.20.0
/// takes text only in a session: an image or audio input is refused before
/// native with its reason ("Image must be preprocessed before being used in
/// SessionAdvanced", `session_utils.cc`); a conversation takes them. On the web
/// `@litert-lm/core` 0.20.0's `Session` takes text only too and decodes whole
/// replies: [generateContentStream] is an [UnsupportedError] there.
///
/// A session that was cancelled ([cancelProcess], or a cancelled
/// [generateContentStream] subscription) is done: LiteRT-LM neither supports
/// nor recommends reusing it (`engine.h`, `session_advanced.h`), so every
/// later call but [close] is a [StateError]. Create a new session, or clone
/// one before cancelling where [clone] is supported.
final class Session {
  Session._(this._handle, this._engineClosed, this._cloneRefusal);

  final SessionHandle _handle;
  final bool Function() _engineClosed;

  /// Why [clone] is refused on this session's engine; null where it is not.
  final String? _cloneRefusal;
  bool _closed = false;
  bool _cancelled = false;

  void _check() {
    if (_closed) throw StateError('The session is closed.');
    if (_engineClosed()) throw StateError('The engine is closed.');
    if (_cancelled) {
      throw StateError(
        'The session was cancelled: LiteRT-LM does not support reusing a '
        'session after cancelProcess. Create a new session.',
      );
    }
  }

  static void _checkInputs(List<InputData> inputs) {
    if (inputs.isEmpty) {
      throw ArgumentError.value(inputs, 'inputs', 'must not be empty');
    }
    for (final input in inputs) {
      final kind = switch (input) {
        TextInputData() => null,
        ImageInputData() => 'Image',
        AudioInputData() => 'Audio',
      };
      if (kind != null) {
        throw UnsupportedError(
          'LiteRT-LM 0.20.0 refuses ${kind.toLowerCase()} in a session '
          '("$kind must be preprocessed before being used in '
          'SessionAdvanced"): a session takes text only. Send media through '
          'a Conversation.',
        );
      }
    }
  }

  /// Prefills [inputs]: Kotlin's `runPrefill`. Several calls add up. Text
  /// only (see [Session]).
  Future<void> runPrefill(List<InputData> inputs) {
    _check();
    _checkInputs(inputs);
    return _handle.runPrefill(inputs);
  }

  /// Decodes the model's continuation of what was prefilled, whole:
  /// Kotlin's `runDecode`.
  Future<String> runDecode() {
    _check();
    return _handle.runDecode();
  }

  /// Prefills [inputs] and decodes the continuation: Kotlin's
  /// `generateContent`. Text only (see [Session]).
  ///
  /// A [cancelProcess] ends it normally, as it ends [generateContentStream]:
  /// it returns the text decoded until then, empty when the stop came during
  /// the prefill or before the call reached native (natively measured: Gemma
  /// 4 E2B on the CPU returned the 16 numbers it had counted, 18 ms after the
  /// stop). [runPrefill] and [runDecode] end the same way. So on the web:
  /// `@litert-lm/core` 0.20.0's decode returns the text decoded until the
  /// cancel (Gemma 4 E2B on WebGPU: 8-21 ms after it). The engine's close
  /// fails a call in flight with a [StateError].
  Future<String> generateContent(List<InputData> inputs) {
    _check();
    _checkInputs(inputs);
    return _handle.generateContent(inputs);
  }

  /// [generateContent], streamed chunk by chunk: Kotlin's
  /// `generateContentStream`. Started when listened to. A [cancelProcess],
  /// during the prefill or the decode or before either started, ends it
  /// normally with what came before; cancelling the subscription stops
  /// native too and drops the rest. Either cancel ends the session (see
  /// [Session]); an error that ends the stream does not, nor does a
  /// subscription cancelled on that error. The engine's close ends it with a [StateError]; reaching
  /// the engine's context window ends it with an error, as Kotlin's
  /// `onError` and the C API's final chunk say. Refused on the web.
  Stream<String> generateContentStream(List<InputData> inputs) {
    _check();
    _checkInputs(inputs);
    final source = _handle.generateContentStream(inputs);
    StreamSubscription<String>? subscription;
    var done = false;
    late final StreamController<String> out;
    out = StreamController<String>(
      onListen: () {
        subscription = source.listen(
          out.add,
          // An error ends the stream (the native stream sends nothing after
          // it): a subscription cancelled on it, as `await for` does, is not
          // the caller's cancel.
          onError: (Object e, StackTrace st) {
            done = true;
            out.addError(e, st);
          },
          onDone: () {
            done = true;
            out.close();
          },
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () {
        if (!done) _cancelled = true;
        return subscription?.cancel();
      },
    );
    return out.stream;
  }

  /// Asks the prefill or decode in flight, or the next call queued behind
  /// another session's, to stop: Kotlin's `cancelProcess`, Swift's `cancel`.
  /// The session is done after it, whether a call ran or not: every later call
  /// but [close] is a [StateError] (see [Session]). Reaches native while the
  /// engine closes too.
  void cancelProcess() {
    if (_closed) return;
    _cancelled = true;
    _handle.cancelProcess();
  }

  /// A new session with this one's context and configuration, independent
  /// of it from then on: Kotlin's `Session.clone()`
  /// (`litert_lm_session_clone`; on the web `Session.clone()`).
  ///
  /// Natively refused with an [UnsupportedError] on a model with linear
  /// attention state (for example Qwen3.5, LFM2): there LiteRT-LM 0.21.0's
  /// clone shares that state with the source, so whichever of the two runs
  /// second continues from the other's. `Conversation.clone()` replays the
  /// messages on such a model instead. On a model whose file could not be
  /// read to tell, the clone is the native one, and the load prints that it
  /// shares that state with the source should the model keep any.
  Future<Session> clone() async {
    _check();
    if (_cloneRefusal case final why?) throw UnsupportedError(why);
    // Only an engine without a refusal reaches here, so its clones have none.
    return Session._(await _handle.clone(), _engineClosed, null);
  }

  /// Deletes the session; a later call is a [StateError]. Its engine's close
  /// deletes it too.
  Future<void> close() {
    if (_closed) return Future.value();
    _closed = true;
    return _handle.close();
  }
}

/// A session over [handle], as an engine makes one; [cloneRefusal] is why
/// [Session.clone] is refused on that engine, null where it is not.
Session newSession(
  SessionHandle handle,
  bool Function() engineClosed, {
  String? cloneRefusal,
}) => Session._(handle, engineClosed, cloneRefusal);
