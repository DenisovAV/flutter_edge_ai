import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';

import 'request_converter.dart';

/// One [gemma.EmbeddingInput] per document: its text parts joined by spaces,
/// its images in order and its one audio clip, so each document gets one
/// vector (a combined input when it has more than one part).
///
/// Media load as a model request's do ([loadMedia]). A part other than text,
/// an image or audio, a second audio clip, a media part nothing types, and a
/// document with no text and no media are INVALID_ARGUMENT. Whether the
/// loaded embedder takes images, audio or a combination is core's answer.
/// [visionTokensPerImage] goes on the inputs that carry an image.
Future<List<gemma.EmbeddingInput>> convertDocuments(
  List<DocumentData> documents,
  MediaDownloads downloads, {
  int? visionTokensPerImage,
}) async {
  final inputs = <gemma.EmbeddingInput>[];
  for (final (index, document) in documents.indexed) {
    downloads.cancel?.throwIfCancelled();
    inputs.add(
      await _convert(document, index, downloads, visionTokensPerImage),
    );
  }
  return inputs;
}

Future<gemma.EmbeddingInput> _convert(
  DocumentData document,
  int index,
  MediaDownloads downloads,
  int? visionTokensPerImage,
) async {
  final text = StringBuffer();
  final images = <Uint8List>[];
  Uint8List? audio;
  for (final part in document.content) {
    if (part.isText) {
      final value = part.text;
      if (value == null || value.isEmpty) continue;
      if (text.isNotEmpty) text.write(' ');
      text.write(value);
      continue;
    }
    if (!part.isMedia) {
      throw GenkitException(
        'Document $index has a part the embedder cannot take; it takes text, '
        'images and audio.',
        status: StatusCode.invalidArgument,
      );
    }
    final loaded = await loadMedia(part.media!, downloads);
    switch (loaded.kind) {
      case 'image':
        images.add(loaded.bytes);
      case 'audio':
        if (audio != null) {
          throw GenkitException(
            'Document $index carries more than one audio clip; an embedding '
            'input takes one.',
            status: StatusCode.invalidArgument,
          );
        }
        audio = loaded.bytes;
      case null:
        throw GenkitException(
          'Cannot tell whether a media part of document $index is an image '
          'or audio: it has no contentType, and neither its URL nor its bytes '
          'say. Set contentType, e.g. image/png or audio/wav.',
          status: StatusCode.invalidArgument,
        );
      default:
        throw GenkitException(
          'Unsupported media type "${loaded.kind}" in document $index: the '
          'embedder takes images and audio.',
          status: StatusCode.invalidArgument,
        );
    }
  }
  if (images.isEmpty && audio == null) {
    if (text.isEmpty) {
      throw GenkitException(
        'Document $index has no text, image or audio part.',
        status: StatusCode.invalidArgument,
      );
    }
    return gemma.EmbeddingInput.text(text.toString());
  }
  return gemma.EmbeddingInput(
    text: text.isEmpty ? null : text.toString(),
    images: images,
    audio: audio,
    visionTokensPerImage: images.isEmpty ? null : visionTokensPerImage,
  );
}
