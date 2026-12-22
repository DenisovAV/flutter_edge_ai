# flutter_edge_ai_mediapipe example

`flutter_edge_ai_mediapipe` is the opt-in MediaPipe Tasks connector for
[`flutter_edge_ai`](https://pub.dev/packages/flutter_edge_ai): Google's MediaPipe
Image Embedder through core's embedding API, on Android arm64, iOS arm64, macOS 15+
on Apple silicon and the web.

```dart
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';

Future<List<double>> embedImage(Uint8List jpegOrPngBytes) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Google's task code may send usage logs; read the README before acknowledging.
  await FlutterEdgeAi.initialize(
    embeddingBackends: [
      MediaPipeEmbeddingBackend(usageLogging: GoogleUsageLogging.acknowledged),
    ],
  );

  await FlutterEdgeAi.installEmbedder()
      .fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)
      .install();

  final embedder = await FlutterEdgeAi.getActiveEmbedder(supportImage: true);
  return embedder.embed(
    EmbeddingInput.image(jpegOrPngBytes),
    taskType: TaskType.sentenceSimilarity,
  );
}
```

The `.task` LLM engine (`MediaPipeEngine`) was removed in 2.0.0: run `.litertlm`
models with [`flutter_edge_ai_litertlm`](https://pub.dev/packages/flutter_edge_ai_litertlm),
or stay on `flutter_edge_ai_mediapipe: ^1.4.0` (see
[MIGRATION.md](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_mediapipe/MIGRATION.md)).
A full runnable app, image search included, lives in the
[`flutter_edge_ai` example](https://github.com/DenisovAV/flutter_edge_ai/tree/main/packages/flutter_edge_ai/example).
