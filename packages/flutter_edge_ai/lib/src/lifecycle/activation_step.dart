import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show recordedFileExists;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';

/// Runs [activate], which makes [spec] the active model of its role, as one
/// step of the registry's lifecycle lane.
///
/// Every file of [spec] must have its install record and be where that record
/// says it is read from: an uninstall that ended while [spec] was being
/// installed may have removed either (B125), Android's one copy of a bundled
/// resource that two records share included. Then nothing is activated, the
/// files installed so far stay installed, and a [StateError] says to install
/// [spec] again. A file a newer version of the app recorded counts as present
/// (no uninstall removes it; loading the model says whose it is). A model
/// that reads no installed file (a built-in OS model) is not checked.
///
/// [guard] runs first in the step: what the caller resolved before the
/// lane (an installation by its id) must still hold, or it throws and
/// nothing is activated.
Future<void> runActivationStep(
  ModelSpec spec, {
  required Future<void> Function() activate,
  Future<void> Function()? guard,
}) async {
  final registry = ServiceRegistry.instance;
  final repository = registry.modelRepository;
  return registry.lifecycleLane.run(() async {
    await guard?.call();
    if (!readsNoFile(spec)) {
      for (final file in spec.files) {
        // Awaited into locals, not `!await a && ...`, which dart2wasm of
        // Dart 3.13.1 misreads (test/web/dart2wasm_await_test.dart).
        final installed = await repository.isInstalled(file.filename);
        final record = installed
            ? await repository.loadModel(file.filename)
            : null;
        if (record != null) {
          if (await recordedFileExists(record)) continue;
          throw StateError(
            '${file.filename} is not where its install record says, so '
            '${spec.name} was not made active. Install ${spec.name} again.',
          );
        }
        final foreign = await repository.isUnknownRecord(file.filename);
        if (!foreign) {
          throw StateError(
            '${file.filename} has no install record, so ${spec.name} was not '
            'made active. Install ${spec.name} again.',
          );
        }
      }
    }
    await activate();
  });
}
