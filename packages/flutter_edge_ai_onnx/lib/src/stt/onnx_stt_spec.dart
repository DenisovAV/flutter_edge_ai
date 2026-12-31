// Which speech-to-text specs the ONNX backend claims (src-only, web-safe):
// shared by the native backend and its web stub.

import 'package:flutter_edge_ai/engine.dart' show SttModelSpec, SttModelType;

/// The file an ORT-GenAI folder is installed by: its model file.
const onnxSttMarkerFile = 'genai_config.json';

/// Whether [spec] is an ORT-GenAI Whisper folder: a Whisper spec whose model
/// file is the folder's `genai_config.json`.
bool isOnnxWhisperSpec(SttModelSpec spec) =>
    spec.sttModelType == SttModelType.whisper &&
    spec.files.first.filename == onnxSttMarkerFile;
