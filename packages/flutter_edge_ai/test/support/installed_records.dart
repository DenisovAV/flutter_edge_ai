import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Records every file of [spec] as installed, without writing a file: an
/// activation is refused for a file with no record.
Future<void> recordFilesOf(ModelSpec spec) async {
  for (final file in spec.files) {
    await ServiceRegistry.instance.modelRepository.saveModel(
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
