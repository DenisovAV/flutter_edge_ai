import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';

/// Internal contract used by core installers after all model files are ready.
///
/// This library is deliberately not exported from `flutter_edge_ai.dart`.
abstract interface class InstalledModelActivation {
  Future<void> activateInstalledModel(
    ModelSpec spec, {
    Future<void> Function()? guard,
  });
}

Future<void> activateInstalledModel(
  ModelFileManager manager,
  ModelSpec spec, {
  Future<void> Function()? guard,
}) async {
  if (manager case final InstalledModelActivation activation) {
    await activation.activateInstalledModel(spec, guard: guard);
    return;
  }
  await guard?.call();

  // A custom platform manager may not implement core's internal capability.
  // Its existing public readiness contract remains the compatible fallback.
  await manager.ensureModelReadyFromSpec(spec);
}
