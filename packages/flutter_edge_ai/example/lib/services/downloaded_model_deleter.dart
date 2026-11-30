import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/services/downloaded_model_loader.dart';
import 'package:flutter_edge_ai_example/services/embedding_catalog_provenance.dart';
import 'package:flutter_edge_ai_example/utils/installed_model_lookup.dart';

class DownloadedModelDeleter {
  const DownloadedModelDeleter._();

  /// Whether deleting [installedId] will also remove its shared tokenizer file.
  static Future<bool> willUninstallTokenizer(String installedId) async {
    final match = resolveCatalog(installedId);
    if (match is! EmbeddingMatch || match.isTokenizer) return false;

    final tokenizerId = match.model.tokenizerFilename;
    // A `.litertlm` bundle carries its own tokenizer: nothing else to remove.
    if (tokenizerId == null || tokenizerId == installedId) return false;
    if (!await FlutterEdgeAi.isModelInstalled(tokenizerId)) return false;
    // The active embedder goes through uninstallEmbedder, which removes its
    // tokenizer whether or not another installed model shares it.
    if (isActiveEmbeddingArtifact(installedId)) return true;

    return !await isEmbeddingTokenizerStillNeeded(
      tokenizerFilename: tokenizerId,
      removedModelFilename: installedId,
    );
  }

  /// Whether deleting [installedId] also removes the embedding model it
  /// belongs to: the active embedder's tokenizer goes through
  /// uninstallEmbedder with its model, since core refuses to delete a file
  /// the active embedder reads.
  static bool willUninstallModelWithTokenizer(String installedId) {
    final match = resolveCatalog(installedId);
    return match is EmbeddingMatch &&
        match.isTokenizer &&
        isActiveEmbeddingArtifact(installedId);
  }

  static Future<void> delete(String installedId) async {
    if (loadedModelIds().contains(installedId)) {
      await DownloadedModelLoader.unloadAllInMemory();
    }
    // uninstallModel refuses a file the active embedder, STT or TTS model
    // reads (its tokenizer too): that role's uninstall closes the model
    // before its files go and clears its identity after.
    if (isActiveEmbeddingArtifact(installedId)) {
      await FlutterEdgeAi.uninstallEmbedder();
      await clearEmbeddingCatalogProvenance();
      return;
    }
    if (_reads(FlutterEdgeAi.activeSttSpec, installedId)) {
      await FlutterEdgeAi.uninstallStt();
      return;
    }
    if (_reads(FlutterEdgeAi.activeTtsSpec, installedId)) {
      await FlutterEdgeAi.uninstallTts();
      return;
    }

    final match = resolveCatalog(installedId);
    if (match is EmbeddingMatch && !match.isTokenizer) {
      await FlutterEdgeAi.uninstallModel(installedId);
      final tokenizerId = match.model.tokenizerFilename;
      if (tokenizerId != null &&
          tokenizerId != installedId &&
          await FlutterEdgeAi.isModelInstalled(tokenizerId) &&
          !await isEmbeddingTokenizerStillNeeded(
            tokenizerFilename: tokenizerId,
            removedModelFilename: installedId,
          )) {
        await FlutterEdgeAi.uninstallModel(tokenizerId);
      }
      await _clearActiveIdentityIfUninstalled(installedId);
      return;
    }

    await FlutterEdgeAi.uninstallModel(installedId);
    await _clearActiveIdentityIfUninstalled(installedId);
  }

  static Future<void> _clearActiveIdentityIfUninstalled(
    String installedId,
  ) async {
    if (activeInferenceModelId() == installedId) {
      await FlutterEdgeAi.clearActiveInferenceIdentity();
    }
  }

  /// Whether the active [spec] reads [installedId].
  static bool _reads(ModelSpec? spec, String installedId) =>
      spec?.files.any((f) => f.filename == installedId) ?? false;
}
