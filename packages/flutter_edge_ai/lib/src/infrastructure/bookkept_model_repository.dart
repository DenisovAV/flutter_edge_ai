import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// The [ModelRepository] every handler and manager writes through: each
/// record written or deleted is followed by the manifest bookkeeping of
/// [InstallStorage] (design 18.2, PR 1). Reads pass through.
final class BookkeptModelRepository implements ModelRepository {
  BookkeptModelRepository(this.inner, this.storage);

  /// The 2.8 records, which [storage] reads and rebuilds directly.
  final ModelRepository inner;
  final InstallStorage storage;

  @override
  Future<void> saveModel(ModelInfo info) async {
    await inner.saveModel(info);
    await storage.recordSaved(info);
  }

  @override
  Future<void> deleteModel(String id) async {
    final existed = await inner.isInstalled(id);
    await inner.deleteModel(id);
    if (existed) await storage.recordDeleted(id);
  }

  @override
  Future<ModelInfo?> loadModel(String id) => inner.loadModel(id);

  @override
  Future<List<ModelInfo>> listInstalled() => inner.listInstalled();

  @override
  Future<bool> isInstalled(String id) => inner.isInstalled(id);

  @override
  Future<List<String>> listUnknownRecordFileNames() =>
      inner.listUnknownRecordFileNames();

  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() =>
      inner.listUnknownRecordOwnedFileNames();

  @override
  Future<bool> isUnknownRecord(String id) => inner.isUnknownRecord(id);
}
