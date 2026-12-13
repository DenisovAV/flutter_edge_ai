// The image generation API is experimental in flutter_edge_ai.
// ignore_for_file: experimental_member_use

import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;

/// [image] as PNG bytes. The web has no `Isolate.run`; core stores the data
/// uncompressed there, which is quick.
Future<Uint8List> encodePng(gemma.GeneratedImage image) async => image.toPng();
