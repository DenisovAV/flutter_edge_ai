import 'package:flutter_edge_ai/engine.dart';

import '../stt/onnx_stt_spec.dart';

/// Speech-to-text for Whisper ORT-GenAI folders: native only. On the web it
/// claims the same specs as natively, so an app is told why, and refuses
/// them: onnxruntime-web has no ORT-GenAI.
class OnnxSttBackend implements SttBackendProvider {
  const OnnxSttBackend({this.backendFallback = true});

  /// As natively; there is nothing to fall back between on the web.
  final bool backendFallback;

  @override
  String get name => 'ONNX STT';

  @override
  int get priority => 10;

  @override
  bool canHandle(SttModelSpec spec) => isOnnxWhisperSpec(spec);

  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async => throw UnsupportedError(
    'ONNX speech-to-text needs ORT-GenAI, which the web does not have '
    '(onnxruntime-web runs no ORT-GenAI folder): OnnxSttBackend runs on '
    'native hosts only',
  );
}
