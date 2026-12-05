import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Runs [activate], which makes [spec] the active model of its role, as one
/// step of [lane].
///
/// Every file of [spec] must have its install record: an uninstall that
/// ended while [spec] was being installed may have removed one (B125). Then
/// nothing is activated and a [StateError] says to install it again. The
/// record is checked, not the bytes. A file a newer version of the app
/// recorded counts as present (no uninstall removes it; loading the model
/// says whose it is). A model that reads no installed file (a built-in OS
/// model) is not checked.
Future<void> runActivationStep(
  ModelSpec spec, {
  required LifecycleLane lane,
  required ModelRepository repository,
  required Future<void> Function() activate,
}) => lane.run(() async {
  if (!readsNoFile(spec)) {
    for (final file in spec.files) {
      // Awaited one by one: dart2wasm in Flutter 3.47.1 (the llama
      // connector's CI SDK) took `!await a && !await b` for true with both
      // true.
      final installed = await repository.isInstalled(file.filename);
      if (installed) continue;
      final foreign = await repository.isUnknownRecord(file.filename);
      if (!foreign) {
        throw StateError(
          '${file.filename} has no install record, so ${spec.name} was not '
          'made active. An uninstall that ran while it was being installed '
          'removes it; install it again.',
        );
      }
    }
  }
  await activate();
});
