// What an ORT-GenAI model directory takes besides text, and how a message's
// media travel with its chat template message. The runtime side: `lib/src/
// onnx_media.dart` holds the rules that read core's `Message`. Pure Dart,
// web-safe; not barrel-exported.
import 'dart:typed_data';

import 'onnx_execution_providers.dart' show onnxPipelinedDecoder;
import 'runtime_types.dart';

/// The model types this package sends images to: ORT-GenAI 0.20.0 has an
/// image processor for them (`multi_modal_processor.cpp`) and their folders
/// were run here. A folder of another type loads as text.
const onnxImageModelTypes = {'lfm2_vl', 'gemma4'};

/// The model types this package sends audio to.
const onnxAudioModelTypes = {'gemma4'};

/// What each type's processor reads in the whole rendered prompt as the
/// place of an image or a clip (ORT-GenAI 0.20.0, `src/models/preprocessing`:
/// `lfm2_vl_image_processor.h`, `gemma4_multimodal_processor.cpp`). A
/// message whose text holds one would misplace every image or clip of every
/// later prompt.
const Map<String, List<String>> _mediaMarkers = {
  'lfm2_vl': ['<image>'],
  'gemma4': ['<|image>', '<|image|>', '<|audio|>', '<|audio>'],
};

/// The key of a chat message's images (`List<Uint8List>`, in order) beside
/// its `role` and `content`.
const onnxImagesKey = 'images';

/// The key of a chat message's audio clips (`List<Uint8List>`, in order).
const onnxAudiosKey = 'audios';

/// `model.type` of [config], a decoded `genai_config.json`.
String? onnxModelType(Object? config) => switch (config) {
  {'model': {'type': final String type}} => type,
  _ => null,
};

Object? _section(Object? config, String name) => switch (config) {
  {'model': final Map model} => model[name],
  _ => null,
};

bool _hasFile(Object? section) => switch (section) {
  {'filename': final String name} => name.isNotEmpty,
  _ => false,
};

const _pipelinedMissing =
    'its decoder is a pipeline (genai_config.json model.decoder.pipeline), '
    'which this package sends no images or audio to';

/// Why [config]'s model (a decoded `genai_config.json`) cannot take images,
/// or null when it can: its type is not one this package sends images to,
/// its decoder is a pipeline, or it names no vision encoder.
String? onnxImageMissing(Object? config) {
  final type = onnxModelType(config);
  if (!onnxImageModelTypes.contains(type)) {
    return 'its model type ${type ?? '(none)'} (genai_config.json '
        'model.type) is not one this package sends images to (lfm2_vl, '
        'gemma4)';
  }
  if (onnxPipelinedDecoder(config)) return _pipelinedMissing;
  final vision = _section(config, 'vision');
  if (!_hasFile(vision)) {
    return 'its genai_config.json names no vision encoder '
        '(model.vision.filename)';
  }
  return null;
}

/// Why [config]'s model cannot take audio, or null when it can: its type is
/// not one this package sends audio to, its decoder is a pipeline, or it
/// names no audio encoder.
String? onnxAudioMissing(Object? config) {
  final type = onnxModelType(config);
  if (!onnxAudioModelTypes.contains(type)) {
    return 'its model type ${type ?? '(none)'} (genai_config.json '
        'model.type) is not one this package sends audio to (gemma4)';
  }
  if (onnxPipelinedDecoder(config)) return _pipelinedMissing;
  if (!_hasFile(_section(config, 'speech'))) {
    return 'its genai_config.json names no audio encoder '
        '(model.speech.filename)';
  }
  return null;
}

/// Why a session's context holds one image at a time.
enum OnnxOneImage {
  /// Its vision encoder's pixel input has a fixed batch of 1.
  fixedBatch,

  /// A Gemma 4 vision encoder on the GPU: with ORT-GenAI 0.20.0 a second
  /// image fails in the encoder (`Reshape_node_1734`), measured with native
  /// ORT-GenAI's WebGPU provider on macOS (2026-12-28). Any GPU provider is
  /// refused alike: the shipped builds have no other.
  gemma4Gpu,
}

/// The images a turn of a model that holds [oneImage] takes: one when its
/// context holds one at a time, else [maxImages].
int onnxMaxImages(int maxImages, OnnxOneImage? oneImage) =>
    oneImage != null ? 1 : maxImages;

/// [OnnxOneImage.gemma4Gpu] when [config]'s model is a Gemma 4 one whose
/// vision encoder runs on the GPU ([visionBackend]), else null.
OnnxOneImage? onnxGpuOneImage(Object? config, RuntimeBackend? visionBackend) =>
    onnxModelType(config) == 'gemma4' && visionBackend == RuntimeBackend.gpu
    ? OnnxOneImage.gemma4Gpu
    : null;

/// What an ONNX GenAI model or session takes besides text: images
/// ([image]) and audio ([audio]); why the model has neither encoder when it
/// has none ([imageMissing], [audioMissing]); at most [maxImages] images a
/// turn, and why a session's context holds one image at a time when it does
/// ([oneImage]);
/// the media markers its text may not hold ([markers]);
/// and where its encoders run ([visionBackend], [audioBackend]; null without
/// that medium).
typedef OnnxMedia = ({
  bool image,
  bool audio,
  String? imageMissing,
  String? audioMissing,
  int maxImages,
  OnnxOneImage? oneImage,
  List<String> markers,
  RuntimeBackend? visionBackend,
  RuntimeBackend? audioBackend,
});

/// What a model or session that takes text only takes.
const OnnxMedia onnxTextOnly = (
  image: false,
  audio: false,
  imageMissing: null,
  audioMissing: null,
  maxImages: 1,
  oneImage: null,
  markers: [],
  visionBackend: null,
  audioBackend: null,
);

/// What a model whose decoded `genai_config.json` is [config] takes, loaded
/// with [supportImage] and [supportAudio]: a medium the model has no encoder
/// for is left out, and the load stays a text load, as LiteRT-LM loads a
/// bundle without that encoder. The backends are the caller's to set.
OnnxMedia onnxModelMedia(
  Object? config, {
  required bool supportImage,
  required bool supportAudio,
  required int maxImages,
  required OnnxOneImage? oneImage,
}) {
  final imageMissing = onnxImageMissing(config);
  final audioMissing = onnxAudioMissing(config);
  return (
    image: supportImage && imageMissing == null,
    audio: supportAudio && audioMissing == null,
    imageMissing: imageMissing,
    audioMissing: audioMissing,
    maxImages: onnxMaxImages(maxImages, oneImage),
    oneImage: oneImage,
    markers: _mediaMarkers[onnxModelType(config)] ?? const [],
    visionBackend: null,
    audioBackend: null,
  );
}

/// What a session of a model that takes [model] takes, opened with [image]
/// and [audio] (unset: the model's own), as `flutter_edge_ai_litertlm`
/// decides it (`sessionTakesMedium`).
OnnxMedia onnxSessionMedia(OnnxMedia model, {bool? image, bool? audio}) => (
  image: onnxSessionTakes(openedWith: image, loaded: model.image),
  audio: onnxSessionTakes(openedWith: audio, loaded: model.audio),
  imageMissing: model.imageMissing,
  audioMissing: model.audioMissing,
  maxImages: model.maxImages,
  oneImage: model.oneImage,
  markers: model.markers,
  visionBackend: model.visionBackend,
  audioBackend: model.audioBackend,
);

/// Whether a session takes a medium: opened with it ([openedWith]; unset,
/// the model's own) and the model loaded with it ([loaded]).
bool onnxSessionTakes({required bool? openedWith, required bool loaded}) =>
    loaded && (openedWith ?? true);

/// The first of [media]'s markers [text] holds, or null.
String? onnxMarkerIn(String text, OnnxMedia media) {
  for (final marker in media.markers) {
    if (text.contains(marker)) return marker;
  }
  return null;
}

/// The [key] media ([onnxImagesKey] or [onnxAudiosKey]) of [message], none
/// when it has none.
List<Uint8List> onnxMediaOfMessage(Map<String, Object> message, String key) =>
    switch (message[key]) {
      final List<Uint8List> media => media,
      _ => const [],
    };

/// Every [key] medium of [messages], in message order.
List<Uint8List> onnxMediaOf(List<Map<String, Object>> messages, String key) => [
  for (final message in messages) ...onnxMediaOfMessage(message, key),
];

/// [messages] as the chat template takes them; the bytes stay out. A
/// message with media gets content parts — its images (`{"type": "image"}`),
/// its text (`{"type": "text", "text": …}`) and its audio
/// (`{"type": "audio"}`), in that order, as litetune renders its LFM2-VL
/// and Gemma 4 folders (core's `MultimodalOrder.forModelType`) — and the
/// template writes each medium's placeholder. Any other message keeps its
/// text.
List<Map<String, Object>> onnxTemplateMessages(
  List<Map<String, Object>> messages,
) => [
  for (final message in messages)
    {
      'role': message['role']!,
      'content': switch ((
        onnxMediaOfMessage(message, onnxImagesKey).length,
        onnxMediaOfMessage(message, onnxAudiosKey).length,
      )) {
        (0, 0) => message['content']!,
        (final images, final audios) => [
          for (var i = 0; i < images; i++) const {'type': 'image'},
          {'type': 'text', 'text': message['content']!},
          for (var i = 0; i < audios; i++) const {'type': 'audio'},
        ],
      },
    },
];
