import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Installs every file of [spec] that has no record yet (its own, or a newer
/// version's) without downloading: a record of the spec's type and, natively,
/// one byte where core reads the file. An activation is refused for a file
/// with no record or not where its record says.
Future<void> recordFilesOf(ModelSpec spec) async {
  final registry = ServiceRegistry.instance;
  final repository = registry.modelRepository;
  for (final file in spec.files) {
    if (await repository.isInstalled(file.filename)) continue;
    if (await repository.isUnknownRecord(file.filename)) continue;
    if (!kIsWeb) {
      final fs = registry.fileSystemService;
      await fs.writeFile(
        await fs.getWriteTargetPath(file.filename),
        Uint8List(1),
      );
    }
    await repository.saveModel(
      ModelInfo(
        id: file.filename,
        source: file.source,
        installedAt: DateTime(2026),
        sizeBytes: 1,
        type: switch (spec.type) {
          ModelManagementType.inference => ModelType.inference,
          ModelManagementType.embedding => ModelType.embedding,
          ModelManagementType.stt => ModelType.stt,
          ModelManagementType.tts => ModelType.tts,
          ModelManagementType.decision => ModelType.decision,
          ModelManagementType.custom => ModelType.custom,
          ModelManagementType.imageGen => ModelType.imageGen,
        },
        hasLoraWeights: false,
      ),
    );
  }
}
