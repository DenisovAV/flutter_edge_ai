// ignore_for_file: avoid_print
import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';

/// Minimal use of `flutter_edge_ai_onnx`: register the engine and the
/// embedding backend, install one ORT-GenAI model and one embedder, then run
/// a chat turn and an embedding. Call from `main()` of a Flutter app.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await FlutterEdgeAi.initialize(
    inferenceEngines: [OnnxEngine()],
    embeddingBackends: [OnnxEmbeddingBackend()],
    // Tokenizers for the embedding arm come from flutter_edge_ai_embeddings.
    embeddingTokenizers: [GemmaEmbeddingTokenizers()],
  );

  // Text generation: an ORT-GenAI model is a directory, installed whole.
  await FlutterEdgeAi.installModel(
    modelType: ModelType.general,
    fileType: ModelFileType.onnx,
  ).fromHuggingFace('microsoft/Phi-3.5-mini-instruct-onnx').install();

  final model = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);
  final chat = await model.openChat();
  await chat.addQueryChunk(
    Message.text(text: 'Say hello in one sentence.', isUser: true),
  );
  await for (final response in chat.generateChatResponseAsync()) {
    if (response is TextResponse) print(response.token);
  }
  await chat.close();
  await model.close();

  // Embeddings: one .onnx file plus its tokenizer.
  await FlutterEdgeAi.installEmbedder()
      .modelFromNetwork(
        'https://huggingface.co/sentence-transformers/all-MiniLM-L6-v2/'
        'resolve/main/onnx/model.onnx',
      )
      .tokenizerFromNetwork(
        'https://huggingface.co/sentence-transformers/all-MiniLM-L6-v2/'
        'resolve/main/tokenizer.json',
      )
      .install();

  final embedder = await FlutterEdgeAi.getActiveEmbedder();
  final vector = await embedder.embed(
    EmbeddingInput.text('On-device AI with ONNX Runtime'),
    taskType: TaskType.none,
  );
  print('embedding dimension: ${vector.length}');
  await embedder.close();
}
