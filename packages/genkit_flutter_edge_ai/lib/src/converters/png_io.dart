// The image generation API is experimental in flutter_edge_ai.
// ignore_for_file: experimental_member_use

import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;

/// [image] as PNG bytes, encoded off the calling isolate: a large image
/// takes long enough to drop frames.
Future<Uint8List> encodePng(gemma.GeneratedImage image) =>
    Isolate.run(image.toPng);
