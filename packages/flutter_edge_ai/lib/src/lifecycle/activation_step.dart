import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Runs [activate], which makes [spec] the active model of its role, as one
/// step of [lane].
///
/// An uninstall that ended while [spec] was being installed may have removed
/// one of its files: then nothing is activated and a [StateError] says to
/// install it again. A file a newer version of the app recorded counts as
/// present (no uninstall removes it; loading the model says whose it is). A
/// model that reads no installed file (a built-in OS model) is not checked.
Future<void> runActivationStep(
  ModelSpec spec, {
  required LifecycleLane lane,
  required ModelRepository repository,
  required Future<void> Function() activate,
}) => lane.run(() async {
  if (!readsNoFile(spec)) {
    for (final file in spec.files) {
      if (!await repository.isInstalled(file.filename) &&
          !await repository.isUnknownRecord(file.filename)) {
        throw StateError(
          '${file.filename} is not installed: an uninstall removed it while '
          '${spec.name} was being installed, so ${spec.name} was not made '
          'active; install it again.',
        );
      }
    }
  }
  await activate();
});
