// The refusal of an image, audio or video message by a session that cannot
// send it (a model loaded without that encoder, core's supportImage /
// supportAudio, or one that takes no video), shared by the native and the web
// session so both refuse alike. Web-safe: pure Dart
// over core's Message.
import 'package:flutter_edge_ai/engine.dart';

/// The error for [message] when it carries an image without [supportImage],
/// audio without [supportAudio] or video without [supportVideo], naming only
/// what is missing; null when the session can send it. Thrown before anything
/// is staged: dropping the bytes instead would let the model answer about media
/// it never received.
UnsupportedError? sessionMediaRefusal(
  Message message, {
  required bool supportImage,
  required bool supportAudio,
  required bool supportVideo,
  required bool web,
}) {
  if (message.videoFrames.isNotEmpty && !supportVideo) {
    return UnsupportedError(
      'This ${web ? 'web ' : ''}.litertlm session takes no video: '
      '${web ? "the web runtime takes none. Natively a" : 'a'} Qwen4 bundle '
      'exported with temporal vision inputs takes it, loaded with '
      'supportImage: true. Send frames as images instead.',
    );
  }
  final image = message.hasImage && !supportImage;
  final audio = message.hasAudio && !supportAudio;
  if (!image && !audio) return null;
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
    'This ${web ? 'web ' : ''}.litertlm session takes no $kinds input: load '
    'the model with $model, and open a chat with $model or a session with '
    '$session, to send it.',
  );
}
