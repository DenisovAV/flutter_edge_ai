// ignore_for_file: avoid_print

/// Example showing how to use genkit_flutter_edge_ai plugin.
///
/// **Prerequisites**: The host Flutter app must:
/// 1. Call `FlutterEdgeAi.initialize()` at startup with its engine registered
/// 2. Install a model via `FlutterEdgeAi.installModel()`
/// 3. Only then create the Genkit instance with this plugin
library;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

Future<void> main() async {
  // 1. Initialize flutter_edge_ai (done once in the app), registering the
  //    engine that runs the model: LiteRtLmEngine from flutter_edge_ai_litertlm
  //    for a `.litertlm` file.
  await FlutterEdgeAi.initialize(inferenceEngines: const [LiteRtLmEngine()]);

  // 2. Install a model (if not already installed).
  final isInstalled = await FlutterEdgeAi.isModelInstalled(
    'Gemma3-1B-IT_multi-prefill-seq_q4_ekv4096.litertlm',
  );
  if (!isInstalled) {
    await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.litertlm,
        )
        .fromAsset('assets/Gemma3-1B-IT_multi-prefill-seq_q4_ekv4096.litertlm')
        .install();
  }

  // 3. Create Genkit with the plugin. The loader holds the load-time
  //    settings: here a 2048-token context window.
  final ai = Genkit(
    plugins: [
      flutterEdgeAi(model: () => FlutterEdgeAi.getActiveModel(maxTokens: 2048)),
    ],
  );

  // 4. Generate a response.
  final response = await ai.generate(
    model: flutterEdgeAi.model(),
    prompt: 'Tell me a short joke about programming.',
  );
  print('Response: ${response.text}');

  // 5. Streaming example.
  final stream = ai.generateStream(
    model: flutterEdgeAi.model(),
    prompt: 'Write a haiku about Dart programming.',
  );

  await for (final chunk in stream) {
    print(chunk.text);
  }

  // 6. With per-request options.
  final creativeResponse = await ai.generate(
    model: flutterEdgeAi.model(),
    prompt: 'Invent a new programming language.',
    config: FlutterEdgeAiModelOptions(
      maxOutputTokens: 512,
      temperature: 1.2,
      topK: 40,
    ),
  );
  print('Creative: ${creativeResponse.text}');
}
