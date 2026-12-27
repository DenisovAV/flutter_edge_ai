// What an ORT-GenAI model directory takes besides text, the native session's
// rules for an image or audio message, and how a message's media travel with
// its chat template message. Pure Dart, web-safe; src-only, not
// barrel-exported.
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';

import 'onnx_execution_providers.dart' show onnxPipelinedModel;

/// The model types whose multimodal processor encodes images in ORT-GenAI
/// 0.20.0 (`multi_modal_processor.cpp`, its processor table).
const onnxImageModelTypes = {
  'phi3v',
  'phi4mm',
  'gemma3',
  'lfm2_vl',
  'gemma4',
  'gemma4_unified',
  'mistral3',
  'qwen2_5_vl',
  'qwen3_vl',
  'qwen3_5',
  'qwen3_5_moe',
  'qwen4_exp',
  'fara',
  'bailing_moe_v3_vl',
  'videochat_flash_qwen',
};

/// The model types whose multimodal processor encodes audio for a chat in
/// ORT-GenAI 0.20.0 (the speech-to-text types, Whisper and Parakeet, are not
/// chat models).
const onnxAudioModelTypes = {
  'phi4mm',
  'gemma4',
  'gemma4_unified',
  'lfm2_audio',
};

/// The model types whose processor takes one audio clip per prompt. Every
/// turn that brings media replays the whole conversation into a new
/// generator, so on these a conversation holds one clip.
const _oneClipModelTypes = {'gemma4', 'gemma4_unified'};

/// The strings each type's processor counts in the whole rendered prompt to
/// place its media (ORT-GenAI 0.20.0): `lfm2_vl_image_processor.h`
/// (`<image>`), `gemma4_multimodal_processor.cpp` (`<|image>`, `<|image|>`,
/// `<|audio|>`, `<|audio>`), `lfm2_audio_processor.h` (`<|audio|>`). A
/// message whose text holds one would misplace every image or clip of every
/// later prompt of its conversation. Other types are not listed: their
/// processors were not read.
const _mediaMarkers = {
  'lfm2_vl': ['<image>'],
  'gemma4': ['<|image>', '<|image|>', '<|audio|>', '<|audio>'],
  'gemma4_unified': ['<|image>', '<|image|>', '<|audio|>', '<|audio>'],
  'lfm2_audio': ['<|audio|>'],
};

/// The media markers [config]'s processor counts in a prompt
/// ([_mediaMarkers]); none for a type whose processor was not read.
List<String> onnxMediaMarkers(Object? config) =>
    _mediaMarkers[onnxModelType(config)] ?? const [];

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

/// Why [modelDir]'s model ([config]) cannot be loaded with
/// `supportImage: true`, or null when it can: its type has no image
/// processor in ORT-GenAI, or its config names no vision encoder
/// (`model.vision.filename`).
String? onnxImageRefusal(Object? config, String modelDir) {
  final type = onnxModelType(config);
  if (!onnxImageModelTypes.contains(type)) {
    return 'The ONNX model $modelDir takes no images: ORT-GenAI has no image '
        'processor for its model type ${type ?? '(none)'} '
        '(genai_config.json model.type). Load it with supportImage: false, '
        'or load a vision export';
  }
  final vision = _section(config, 'vision');
  // A pipelined model (`Qwen2_5_VL_PipelineModel`) may run its vision
  // encoder as a three-stage pipeline instead of one file.
  final pipelined =
      onnxPipelinedModel(config) &&
      vision is Map &&
      vision['pipeline'] is List &&
      (vision['pipeline'] as List).isNotEmpty;
  if (!_hasFile(vision) && !pipelined) {
    return 'The ONNX model $modelDir takes no images: its genai_config.json '
        'names no vision encoder (model.vision.filename). Load it with '
        'supportImage: false, or load a vision export';
  }
  return null;
}

/// Why [modelDir]'s model ([config]) cannot be loaded with
/// `supportAudio: true`, or null when it can: its type has no audio
/// processor in ORT-GenAI for a chat, or its config names no audio encoder
/// (`model.speech.filename`).
String? onnxAudioRefusal(Object? config, String modelDir) {
  final type = onnxModelType(config);
  if (!onnxAudioModelTypes.contains(type)) {
    return 'The ONNX model $modelDir takes no audio: ORT-GenAI has no audio '
        'processor for its model type ${type ?? '(none)'} '
        '(genai_config.json model.type). Load it with supportAudio: false, '
        'or load an export with an audio encoder';
  }
  if (!_hasFile(_section(config, 'speech'))) {
    return 'The ONNX model $modelDir takes no audio: its genai_config.json '
        'names no audio encoder (model.speech.filename). Load it with '
        'supportAudio: false, or load an export with an audio encoder';
  }
  if (onnxPipelinedModel(config)) {
    return 'The ONNX model $modelDir takes no audio: its decoder is a '
        'pipeline (genai_config.json model.decoder.pipeline), and ORT-GenAI '
        "0.20.0's pipelined $type model drops the audio encoder. Load it "
        'with supportAudio: false, or load an export without a decoder '
        'pipeline';
  }
  return null;
}

/// Whether [config]'s model takes one audio clip per prompt, so one per
/// conversation here.
bool onnxOneClipPerConversation(Object? config) =>
    _oneClipModelTypes.contains(onnxModelType(config));

/// Whether a session takes a medium: opened with it ([openedWith]; unset,
/// the model's own) and the model loaded with it ([loaded]), as
/// `flutter_edge_ai_litertlm` decides it (`sessionTakesMedium`).
bool onnxSessionTakes({required bool? openedWith, required bool loaded}) =>
    loaded && (openedWith ?? true);

/// The images of [message]: [Message.images] when it has any, else its
/// [Message.imageBytes] — the rule of the LiteRT-LM, MediaPipe, llama and
/// built-in AI sessions. The factories set both to the same photo, and
/// staging both would show the model the photo twice.
List<Uint8List> onnxImagesOf(Message message) =>
    message.images.isNotEmpty ? message.images : [?message.imageBytes];

/// The refusal of [message] by a session that takes images
/// ([supportImage]), audio ([supportAudio]) and at most [maxImages] images a
/// message, or null when it can send it. An image or audio the session does
/// not take is an [UnsupportedError]; an image or a clip in a format
/// ORT-GenAI does not decode, more images than [maxImages], or a [content]
/// holding one of the processor's [markers] in a session that takes media,
/// an [ArgumentError] on `message`. Video is refused on every ONNX session.
/// [clipHeld] says the conversation already holds an audio clip of a model
/// that takes one per conversation ([onnxOneClipPerConversation]), and
/// [oneImage] with [imagesHeld] the same for images of a model whose vision
/// encoder takes one image: going past either is an [UnsupportedError].
/// Checked before anything is staged: dropping the bytes instead would let
/// the model answer about media it never received.
Error? onnxMessageRefusal(
  Message message, {
  required bool supportImage,
  required bool supportAudio,
  int maxImages = 1,
  bool clipHeld = false,
  bool oneImage = false,
  int imagesHeld = 0,
  String? content,
  List<String> markers = const [],
}) {
  if (message.videoFrames.isNotEmpty) {
    return UnsupportedError(
      'This ONNX GenAI session takes no video: ORT-GenAI 0.20.0 has no video '
      'input. Send frames as images instead.',
    );
  }
  final image = message.hasImage && !supportImage;
  final audio = message.hasAudio && !supportAudio;
  if (image || audio) {
    final kinds = [if (image) 'image', if (audio) 'audio'].join(' and ');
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
  if ((supportImage || supportAudio) && content != null) {
    for (final marker in markers) {
      if (content.contains(marker)) {
        return ArgumentError(
          'holds $marker, which this model\'s multimodal processor reads as '
              'the place of an image or a clip in every later prompt of the '
              'conversation: remove it from the text',
          'message',
        );
      }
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
    if (clipHeld) {
      return UnsupportedError(
        'This ONNX GenAI conversation already holds an audio clip, and its '
        "model's processor takes one clip per prompt: every turn with media "
        'replays the whole conversation, so a conversation holds one. Start '
        'a new chat or session for another clip.',
      );
    }
  }
  if (oneImage && imagesHeld + images.length > 1) {
    return UnsupportedError(
      "This ONNX GenAI model's vision encoder takes one image per prompt "
      '(its pixel input has a fixed batch of 1), and every turn with media '
      'replays the whole conversation, so a conversation holds one image. '
      'Start a new chat or session for another image.',
    );
  }
  if (images.length > maxImages) {
    return ArgumentError(
      'has ${images.length} images; this model takes at most $maxImages a '
          'message (maxNumImages: $maxImages). getActiveModel(maxNumImages: '
          '...) sets it',
      'message',
    );
  }
  return null;
}

/// [message]'s media, as a chat message carries them: its images under
/// [onnxImagesKey], its clip under [onnxAudiosKey], each only when there is
/// one.
Map<String, Object> onnxMediaEntries(Message message) => {
  if (onnxImagesOf(message) case final images when images.isNotEmpty)
    onnxImagesKey: images,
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

/// [messages] as the chat template takes them: a message with media gets
/// content parts in litetune's order — its images first, then its text, then
/// its audio (`{"type": "image"}`, `{"type": "text", "text": …}`,
/// `{"type": "audio"}`) — and the template writes each medium's placeholder;
/// any other message keeps its text content. The bytes stay out.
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
