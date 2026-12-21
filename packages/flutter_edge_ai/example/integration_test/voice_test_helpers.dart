// Shared helpers for voice-loop integration tests.
// Not a test file — imported by voice_*_test.dart files.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show
        SpeechRecognizer,
        StreamingSttInfo,
        TranscribeStreamOptions,
        TranscriptUpdate;
import 'package:flutter/semantics.dart' show SemanticsBinding;
import 'package:path_provider/path_provider.dart';

import 'local_model_file_io.dart' show macosStagedFilePath;

/// Waits until an iOS simulator has switched semantics on, at most 10 s; for
/// `setUpAll`. Flutter always does it there when the app's view first appears
/// (FlutterViewController's `onAccessibilityStatusChanged`), and a test that has
/// begun by then fails with "A SemanticsHandle was active at the end of the
/// test". Returns at once everywhere else.
Future<void> awaitSimulatorSemantics() async {
  // Dart has no environment on iOS; the app's path tells.
  if (!Platform.isIOS ||
      !Platform.resolvedExecutable.contains('/CoreSimulator/')) {
    return;
  }
  final waited = Stopwatch()..start();
  while (!SemanticsBinding.instance.platformDispatcher.semanticsEnabled &&
      waited.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// Resolve a device-local staged model file (no network, no token) — the same
/// convention [voice_loop_test.dart]'s `_stagedLlmPath` uses, so these tests run
/// on every platform, not just Android. macOS: ~/models (container Documents
/// fallback); other desktop and iOS: app Documents; Android:
/// /data/local/tmp/flutter_gemma_test/. Returns null when no staged file is
/// present.
Future<String?> stagedModelPath(String filename) async {
  if (Platform.isAndroid) {
    final p = '/data/local/tmp/flutter_gemma_test/$filename';
    return File(p).existsSync() ? p : null;
  }
  if (Platform.isMacOS) {
    final p = macosStagedFilePath(filename);
    return p != null && File(p).existsSync() ? p : null;
  }
  final docs = await getApplicationDocumentsDirectory();
  final p = '${docs.path}/$filename';
  return File(p).existsSync() ? p : null;
}

/// A [SpeechRecognizer] that ignores the PCM and returns a fixed transcript, so
/// voice ITs exercise the LLM/tools/TTS path deterministically (real STT is
/// covered by voice_loop_test.dart / stt_moonshine_test.dart).
final class FixedTranscriptRecognizer extends SpeechRecognizer {
  @override
  StreamingSttInfo? get streaming => null;

  @override
  Stream<TranscriptUpdate> transcribeStream(
    Stream<Uint8List> pcm16kMono, {
    String? language,
    TranscribeStreamOptions options = const TranscribeStreamOptions(),
  }) => Stream.error(UnsupportedError('this model does not stream'));

  @override
  Future<void> flush() =>
      Future.error(StateError('flush: no transcribeStream is running'));

  FixedTranscriptRecognizer(this.transcript);

  final String transcript;

  @override
  String? language;

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async =>
      transcript;

  @override
  Future<void> closeModel() async {}
}
