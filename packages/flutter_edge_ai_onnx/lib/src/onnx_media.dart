// What an ORT-GenAI model directory takes besides text, the native session's
// rules for an image or audio message, and how a message's media travel with
// its chat template message. Pure Dart, web-safe; src-only, not
// barrel-exported.
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';

import 'onnx_execution_providers.dart' show onnxPipelinedDecoder;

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

/// The image formats ORT-GenAI decodes on every host: onnxruntime-extensions'
/// own decoder (libpng, libjpeg), which builds without the Apple and Windows
/// system codecs use.
const onnxImageFormats = [EncodedMediaFormat.jpeg, EncodedMediaFormat.png];

/// The audio formats onnxruntime-extensions' `AudioDecoder` reads (dr_wav,
/// dr_mp3, dr_flac).
const onnxAudioFormats = [
  EncodedMediaFormat.wav,
  EncodedMediaFormat.mp3,
  EncodedMediaFormat.flac,
];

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
OnnxOneImage? onnxGpuOneImage(
  Object? config,
  PreferredBackend? visionBackend,
) => onnxModelType(config) == 'gemma4' && visionBackend == PreferredBackend.gpu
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
  PreferredBackend? visionBackend,
  PreferredBackend? audioBackend,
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

/// The images of [message]: [Message.images] when it has any, else its
/// [Message.imageBytes] — the rule of the LiteRT-LM, MediaPipe, llama and
/// built-in AI sessions. The factories set both to the same photo, and
/// staging both would show the model the photo twice.
List<Uint8List> onnxImagesOf(Message message) =>
    message.images.isNotEmpty ? message.images : [?message.imageBytes];

/// The first of [media]'s markers [text] holds, or null.
String? onnxMarkerIn(String text, OnnxMedia media) {
  for (final marker in media.markers) {
    if (text.contains(marker)) return marker;
  }
  return null;
}

/// The refusal of [message] by a session that takes [media], or null when
/// it can send it. An image or audio the session does not take is an
/// [UnsupportedError], and so is video, on every ONNX session; an image or a
/// clip in a format ORT-GenAI does not decode, a turn of more than
/// `maxImages` images ([imagesInTurn] staged in it before this message), or
/// a [content] holding one of the processor's markers in a session that
/// takes media, an [ArgumentError] on `message`; a second image while the
/// context holds one, on a model whose context holds one at a time
/// ([OnnxOneImage]: a vision encoder with a fixed batch of 1, or a Gemma 4
/// one on the GPU; [imagesHeld] in the context before this message), an
/// [UnsupportedError]. A message that never reaches the prompt
/// ([reachesPrompt] false: `systemInfo`, `thinking`) sends no image, so
/// neither limit counts it. Checked before
/// anything is staged: dropping the bytes instead would let the model
/// answer about media it never received.
Error? onnxMessageRefusal(
  Message message, {
  required OnnxMedia media,
  int imagesInTurn = 0,
  int imagesHeld = 0,
  String? content,
  bool reachesPrompt = true,
}) {
  if (message.videoFrames.isNotEmpty) {
    return UnsupportedError(
      'This ONNX GenAI session takes no video: ORT-GenAI 0.20.0 has no video '
      'input. Send frames as images instead.',
    );
  }
  final image = message.hasImage && !media.image;
  final audio = message.hasAudio && !media.audio;
  if (image || audio) return _mediaRefusal(media, image: image, audio: audio);
  if ((media.image || media.audio) && content != null) {
    if (onnxMarkerIn(content, media) case final marker?) {
      return ArgumentError(
        "holds $marker, which this model's multimodal processor reads as the "
            'place of an image or a clip in every later prompt of the '
            'conversation: remove it from the text',
        'message',
      );
    }
  }
  final images = onnxImagesOf(message);
  for (final bytes in images) {
    final format = sniffEncodedMediaFormat(bytes);
    if (!onnxImageFormats.contains(format)) {
      return ArgumentError(
        'has an image ORT-GenAI does not decode (${format?.name ?? 'an '
                'unknown format'}): send JPEG or PNG',
        'message',
      );
    }
  }
  if (message.audioBytes case final clip?) {
    final format = sniffEncodedMediaFormat(clip);
    if (!onnxAudioFormats.contains(format)) {
      return ArgumentError(
        'has audio ORT-GenAI does not decode (${format?.name ?? 'an unknown '
                'format'}): send WAV, MP3 or FLAC',
        'message',
      );
    }
  }
  // A message that never reaches the prompt (`systemInfo`, `thinking`)
  // sends no image: nothing to count.
  if (!reachesPrompt) return null;
  final inContext = imagesHeld + images.length;
  if (media.oneImage case final why? when inContext > 1) {
    const another =
        'Start a new chat or session, or call clearHistory(), for another '
        'image';
    return UnsupportedError(switch (why) {
      OnnxOneImage.fixedBatch =>
        "This ONNX GenAI model's vision encoder takes one image per prompt "
            '(its pixel input has a fixed batch of 1), and every turn with '
            'media replays the whole conversation, so the context holds one '
            'image at a time; with this message it would hold $inContext. '
            '$another.',
      OnnxOneImage.gemma4Gpu =>
        "This Gemma 4 ONNX GenAI model's vision encoder runs on the GPU, "
            'where with ORT-GenAI 0.20.0 a second image in a prompt fails in '
            'the encoder (Reshape_node_1734), and every turn with media '
            'replays the whole conversation, so the context holds one image '
            'at a time; with this message it would hold $inContext. '
            '$another, or load a CPU export of the model on the CPU '
            '(preferredBackend: PreferredBackend.cpu), where the vision '
            'encoder runs on the CPU.',
    });
  }
  if (imagesInTurn + images.length > media.maxImages) {
    return ArgumentError(
      'brings the turn to ${imagesInTurn + images.length} images; this model '
          'takes at most ${media.maxImages} a turn (maxNumImages: '
          '${media.maxImages}; consecutive messages of one role are one turn '
          'of the chat template). getActiveModel(maxNumImages: ...) sets it',
      'message',
    );
  }
  return null;
}

UnsupportedError _mediaRefusal(
  OnnxMedia media, {
  required bool image,
  required bool audio,
}) {
  final kinds = [if (image) 'image', if (audio) 'audio'].join(' and ');
  final missing = [
    if (image && media.imageMissing != null)
      '${media.imageMissing}; a vision export of the model takes images',
    if (audio && media.audioMissing != null)
      '${media.audioMissing}; a speech export of the model takes audio',
  ];
  if (missing.isNotEmpty) {
    return UnsupportedError(
      'This ONNX GenAI session takes no $kinds input: ${missing.join('; ')}.',
    );
  }
  final model = [
    if (image) 'supportImage: true',
    if (audio) 'supportAudio: true',
  ].join(' and ');
  final session = [
    if (image) 'enableVisionModality: true',
    if (audio) 'enableAudioModality: true',
  ].join(' and ');
  return UnsupportedError(
    'This ONNX GenAI session takes no $kinds input: load the model with '
    '$model, and open a chat with $model or a session with $session, to '
    'send it.',
  );
}

/// [message]'s media, as a chat message carries them: its images under
/// [onnxImagesKey], its clip under [onnxAudiosKey], each only when there is
/// one.
Map<String, Object> onnxMediaEntries(Message message) => {
  if (onnxImagesOf(message) case final images when images.isNotEmpty)
    // A copy: the caller's list, counted when it was staged, may change.
    onnxImagesKey: List.of(images),
  if (message.audioBytes case final clip?) onnxAudiosKey: [clip],
};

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
