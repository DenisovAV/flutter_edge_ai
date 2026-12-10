/// On-device speech-to-text and text-to-speech for flutter_edge_ai, via the
/// LiteRT C API + `dart:ffi`.
///
/// Opt-in. Add to pubspec.yaml and pass instances to
/// `FlutterEdgeAi.initialize(sttBackends: [LiteRtSttBackend()], ttsBackends:
/// [LiteRtTtsBackend()])`.
///
/// ```dart
/// import 'package:flutter_edge_ai/flutter_edge_ai.dart';
/// import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
///
/// await FlutterEdgeAi.initialize(
///   sttBackends: [LiteRtSttBackend()],
///   ttsBackends: [LiteRtTtsBackend()],
/// );
/// ```
library;

export 'src/litert_stt_backend_stub.dart'
    if (dart.library.ffi) 'src/litert_stt_backend.dart';
export 'src/litert_tts_backend_stub.dart'
    if (dart.library.ffi) 'src/litert_tts_backend.dart';

// The models this package runs, generated from the project's model registry:
// `LiteRtSpeechModels.moonshineTiny`, `LiteRtSpeechModels.matchaTts`. Plain
// Dart on every platform; nothing runs on the web.
export 'src/catalog/speech_catalog.dart'
    hide debugSpeechCatalogAbi, debugSpeechCatalogOnWeb;
export 'src/catalog/speech_hugging_face_resolver.dart'
    show LiteRtSpeechHuggingFaceResolver;

// Voice activity detection: Silero VAD on its own worker isolate. The policy
// and event types are plain Dart; the detector is native-only, and its web arm
// throws at create.
export 'src/vad/vad_event.dart';
export 'src/vad/vad_options.dart';
export 'src/vad/voice_activity_detector_stub.dart'
    if (dart.library.ffi) 'src/vad/voice_activity_detector.dart'
    show VoiceActivityDetector;

// Voice loop — pure-Dart orchestration (no ffi), exported unconditionally.
export 'src/voice/voice_event.dart';
export 'src/voice/voice_responder.dart';
export 'src/voice/voice_session.dart';

// Qwen3-TTS supported-language list — dependency-free, safe on every
// platform. The single source of truth for both the create-time
// language validator (`LiteRtSpeechSynthesizer.create`) and a UI language
// picker; see `qwen3_languages.dart`'s header for why it's a separate file
// from `qwen3_prompt.dart` (which is native-only, via `dart:io`).
export 'src/qwen3/qwen3_languages.dart';
