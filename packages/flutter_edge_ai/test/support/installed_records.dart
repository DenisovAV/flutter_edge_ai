import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Records every file of [spec] that has no record yet (its own, or a newer
/// version's) as installed, without writing a file: an activation is refused
/// for a file with no record.
Future<void> recordFilesOf(ModelSpec spec) async {
  final repository = ServiceRegistry.instance.modelRepository;
  for (final file in spec.files) {
    if (await repository.isInstalled(file.filename) ||
        await repository.isUnknownRecord(file.filename)) {
      continue;
    }
    await repository.saveModel(
      ModelInfo(
        id: file.filename,
        source: file.source,
        installedAt: DateTime(2026),
        sizeBytes: 1,
        type: ModelType.inference,
        hasLoraWeights: false,
      ),
    );
  }
}
