// Web-safe: on the web the registry holds no install storage v2, and each
// call here returns at once.

import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show FileExpectation;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_storage.dart'
    show V2Storage;

/// Installs [spec]'s files through install storage v2 when it holds them
/// (native network and asset files) and
/// returns what it installed as: checked against [expected], published,
/// not yet active. Returns null, having done nothing, for a spec that stays
/// on the 2.8 path (`fromFile`, bundled, a built-in OS model, the web).
///
/// [active] are the active models read before the install; [progress]
/// holds one callback per file of [spec]; [beforeInstalling] runs once the
/// spec is known to install through v2, before anything is written, with
/// the files (by name) that will not be transferred and their sizes.
Future<InstallationDraft?> installThroughV2(
  ModelSpec spec, {
  required Map<String, FileExpectation> expected,
  required List<ModelSpec> active,
  CancelToken? cancelToken,
  List<void Function(int percent)?> progress = const [],
  Future<void> Function(Map<String, int> ready)? beforeInstalling,
}) async {
  final v2 = ServiceRegistry.instance.v2Storage;
  if (v2 == null) return null;
  final draft = await v2.draftFor(spec);
  if (draft == null) return null;
  final expectedSizes = {
    for (final MapEntry(key: name, value: e) in expected.entries) name: ?e.size,
  };
  if (beforeInstalling != null) {
    await beforeInstalling(
      await v2.readyFiles(draft, expectedSizes: expectedSizes),
    );
  }
  await v2.install(
    draft,
    expectedSizes: expectedSizes,
    active: active,
    cancelToken: cancelToken,
    progress: progress,
  );
  return draft;
}

/// After [draft] installed through [installThroughV2] is active (or
/// published, when not to be made active): the installations of its role
/// it replaces go (7.5, new first).
Future<void> removeReplacedBy(
  InstallationDraft draft, {
  List<ModelSpec> Function()? active,
}) async =>
    ServiceRegistry.instance.v2Storage?.removeReplaced(draft, active: active);

/// Before [spec] installs on the 2.8 path: whether it is an install
/// storage v2 installation already (a `fromFile` of the paths core gave for
/// one), which is made active as it is, nothing written. Otherwise [check]
/// runs (the install's refusals), then the installations of its slot
/// listing its names are uninstalled ([V2Storage.clearFor]; [StateError]
/// for a name another model holds), and false is returned.
Future<bool> prepareLegacyInstall(
  ModelSpec spec, {
  required Future<void> Function() check,
}) async {
  final v2 = ServiceRegistry.instance.v2Storage;
  if (v2 != null && await v2.installationOf(spec) != null) return true;
  await check();
  await v2?.clearFor(spec);
  return false;
}
