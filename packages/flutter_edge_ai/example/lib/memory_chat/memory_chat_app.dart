import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';

import '../gemma_bootstrap.dart' show exampleRag;
import '../models/embedding_model.dart' show embedderBackendForProfile;
import '../multimodal_rag/multimodal_rag_platform.dart' show isIosSimulator;
import '../rag_demo/rag_storage_location.dart';
import '../utils/installed_model_lookup.dart';
import 'memory_chat_controller.dart';
import 'memory_chat_recall.dart';
import 'memory_chat_transcripts.dart';

/// What the screen needs that is missing, said to the user.
final class MemoryChatSetupException implements Exception {
  const MemoryChatSetupException(this.message, {required this.missing});

  final String message;

  /// The model list that fixes it.
  final MemoryChatMissing missing;

  @override
  String toString() => message;
}

enum MemoryChatMissing { languageModel, embedder }

/// The longest reply, in tokens: recalled replies go back into prompts.
const kMemoryChatMaxOutputTokens = 256;

/// For a model outside the catalog, as the Knowledge screen's defines:
/// `cpu`, `gpu` or `npu`, and the context window (else 4096).
const _llmBackendDefine = String.fromEnvironment('MEMORY_CHAT_LLM_BACKEND');
const _llmMaxTokensDefine = int.fromEnvironment('MEMORY_CHAT_LLM_MAX_TOKENS');

/// Completes once the controller opened last is closed (or its open
/// failed). The next open waits for it: the web SQLite store refuses a
/// location that is still open, also one whose open is still running.
Future<void> _released = Future.value();

/// The completer [_released] waits on, per controller.
final _releaseOf = Expando<Completer<void>>('memory chat release');

/// The screen's chat, memory and saved transcripts, over the active language
/// model and the active embedding model. The caller closes them with
/// [closeMemoryChat].
Future<MemoryChatController> openMemoryChat() async {
  final previous = _released;
  final release = Completer<void>();
  _released = release.future;
  await previous;
  try {
    final controller = await _open();
    _releaseOf[controller] = release;
    return controller;
  } catch (_) {
    release.complete();
    rethrow;
  }
}

Future<MemoryChatController> _open() async {
  if (!FlutterEdgeAi.hasActiveModel()) {
    throw const MemoryChatSetupException(
      'No language model is active. Pick one under Inference Models.',
      missing: MemoryChatMissing.languageModel,
    );
  }
  if (FlutterEdgeAi.activeEmbedderSpec == null) {
    throw const MemoryChatSetupException(
      'No embedding model is active. Install one under Embedding Models '
      '(EmbeddingGemma 2 Text 270M is enough).',
      missing: MemoryChatMissing.embedder,
    );
  }
  final profileId = await activeEmbeddingProfileId();
  if (profileId == null) {
    throw const MemoryChatSetupException(
      "The active embedding model is not one of the example's, so its "
      'embedding space has no name. Pick one under Embedding Models.',
      missing: MemoryChatMissing.embedder,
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
    embedder: FlutterEdgeAiActiveEmbedder(
      profileId: profileId,
      preferredBackend: embedderBackendForProfile(profileId),
    ),
  );
  try {
    final chat = await _openChat();
    return MemoryChatController(
      chat: InferenceChatModel(chat),
      memory: MemoryChatRecall(index),
      transcripts: MemoryChatTranscripts(
        const PreferencesMemoryChatStore(),
        profileId: profileId,
      ),
    );
  } catch (_) {
    await _disposeKeepingFirstError(index);
    rethrow;
  }
}

/// Closes what [openMemoryChat] opened: the chat, then the index. The
/// language model stays loaded, as the app's active model. Both are closed
/// when the first fails, and the first error is the one thrown.
Future<void> closeMemoryChat(MemoryChatController controller) async {
  try {
    try {
      await controller.close();
    } catch (_) {
      await _disposeKeepingFirstError(controller.memory.index);
      rethrow;
    }
    await controller.memory.index.dispose();
  } finally {
    final release = _releaseOf[controller];
    if (release != null && !release.isCompleted) release.complete();
  }
}

/// Disposes [index] after another failure, which stays the one thrown.
Future<void> _disposeKeepingFirstError(RagIndex index) async {
  try {
    await index.dispose();
  } catch (e) {
    debugPrint('[Memory chat] the index did not close either: $e');
  }
}

Future<InferenceChat> _openChat() async {
  final id = activeInferenceModelId();
  final model = switch (id == null ? null : resolveCatalog(id)) {
    InferenceMatch(:final model) => model,
    _ => null,
  };
  if (kIsWeb) await _releaseVisionEncoder();
  // The model list's parameters, so a model it loaded is reused, not
  // rebuilt (a vision model too: this screen sends text only). A backend
  // picked in Chat's selector differs, and the model is loaded again.
  final inference = await FlutterEdgeAi.getActiveModel(
    maxTokens: _llmMaxTokensDefine > 0
        ? _llmMaxTokensDefine
        : model?.maxTokens ?? 4096,
    preferredBackend: await isIosSimulator()
        ? PreferredBackend.cpu
        : switch (_llmBackendDefine) {
            'cpu' => PreferredBackend.cpu,
            'gpu' => PreferredBackend.gpu,
            'npu' => PreferredBackend.npu,
            _ => model?.preferredBackend,
          },
    supportImage: model?.supportImage ?? false,
    supportAudio: model?.supportAudio ?? false,
    maxNumImages: model?.maxNumImages,
  );
  return inference.openChat(
    temperature: model?.temperature,
    topK: model?.topK,
    topP: model?.topP,
    modelType: model?.modelType,
    maxOutputTokens: kMemoryChatMaxOutputTokens,
    systemInstruction:
        'You are a helpful assistant. A message may start with notes from '
        'earlier conversations with the same user; use them when they '
        'answer the question, and do not mention them otherwise.',
  );
}

/// On the web, EmbeddingGemma 2's vision encoder and a `.litertlm` language
/// model do not fit in the page's memory together: an embedder another
/// screen loaded with images is closed, and recall loads it again for text
/// alone (as the Knowledge screen does).
Future<void> _releaseVisionEncoder() async {
  final embedder = FlutterEdgeAiPlugin.instance.initializedEmbeddingModel;
  if (embedder == null || embedder.isClosed) return;
  if (!embedder.modalities.contains(EmbeddingModality.image)) return;
  debugPrint('[Memory chat] web: releasing the vision encoder for the LLM');
  await embedder.close();
}
