import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';

import '../gemma_bootstrap.dart' show exampleRag;
import '../multimodal_rag/multimodal_rag_platform.dart' show isIosSimulator;
import '../rag_demo/rag_storage_location.dart';
import '../utils/installed_model_lookup.dart';
import 'memory_chat_controller.dart';
import 'memory_chat_recall.dart';
import 'memory_chat_transcripts.dart';

/// What the screen needs that is missing, said to the user.
final class MemoryChatSetupException implements Exception {
  const MemoryChatSetupException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The screen's chat, memory and saved transcripts, over the active language
/// model and the active embedding model. [MemoryChatController.chat] and
/// [MemoryChatController.memory]'s index belong to the caller, who closes
/// them ([closeMemoryChat]).
Future<MemoryChatController> openMemoryChat() async {
  if (!FlutterEdgeAi.hasActiveModel()) {
    throw const MemoryChatSetupException(
      'No language model is active. Pick one under Inference Models.',
    );
  }
  if (FlutterEdgeAi.activeEmbedderSpec == null) {
    throw const MemoryChatSetupException(
      'No embedding model is active. Install one under Embedding Models '
      '(EmbeddingGemma 2 Text 270M is enough).',
    );
  }
  final profileId = await activeEmbeddingProfileId();
  if (profileId == null) {
    throw const MemoryChatSetupException(
      "The active embedding model is not one of the example's, so its "
      'embedding space has no name. Pick one under Embedding Models.',
    );
  }

  // One location per embedding space: vectors of another model never mix
  // with these.
  final index = await exampleRag.open(
    spec: VectorStoreSpec(
      providerId: SqliteVectorStoreProvider.providerId,
      location: await resolveRagStorageLocation('memory_chat_$profileId.db'),
      filterSchema: kMemoryChatFilterSchema,
      enableTextSearch: true,
    ),
    embedder: FlutterEdgeAiActiveEmbedder(profileId: profileId),
  );
  try {
    final chat = await _openChat();
    return MemoryChatController(
      chat: chat,
      memory: MemoryChatRecall(index),
      transcripts: MemoryChatTranscripts(const PreferencesMemoryChatStore()),
    );
  } catch (_) {
    await index.dispose();
    rethrow;
  }
}

/// Closes what [openMemoryChat] opened. The language model stays loaded: it
/// is the app's active model.
Future<void> closeMemoryChat(MemoryChatController controller) async {
  try {
    await controller.chat.close();
  } finally {
    await controller.memory.index.dispose();
  }
}

Future<InferenceChat> _openChat() async {
  final id = activeInferenceModelId();
  final model = switch (id == null ? null : resolveCatalog(id)) {
    InferenceMatch(:final model) => model,
    _ => null,
  };
  final inference = await FlutterEdgeAi.getActiveModel(
    maxTokens: model?.maxTokens ?? 4096,
    preferredBackend: await isIosSimulator()
        ? PreferredBackend.cpu
        : model?.preferredBackend,
  );
  return inference.openChat(
    temperature: model?.temperature,
    topK: model?.topK,
    topP: model?.topP,
    modelType: model?.modelType,
    systemInstruction:
        'You are a helpful assistant. A message may start with notes from '
        'earlier conversations with the same user; use them when they '
        'answer the question, and do not mention them otherwise.',
  );
}
