// Web-safe: on the web the registry holds no install storage v2, and each
// call here returns at once.

import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show FileExpectation, activeModelsOf;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/embedding/embedder_cache.dart'
    show embedderCacheOf;
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/lifecycle/inference_model_cache.dart'
    show inferenceModelCacheOf;
import 'package:flutter_edge_ai/src/lifecycle/speech_model_cache.dart'
    show sttRemovalOf, ttsRemovalOf;
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show CopyRelease;
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/model_management/v2/replacement.dart'
    show slotOf;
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

/// The active model of [spec]'s own slot (its role and main path; a voice
/// by its type) that an install of [spec] replaces, with its install
/// storage v2 installation: read before the install. Null when the slot has
/// no active model, or one the 2.8 path installed.
typedef ActiveOfSlot = ({ModelSpec model, String installationId});

/// [ActiveOfSlot] of [spec] among [active].
Future<ActiveOfSlot?> activeOfSlot(
  ModelSpec spec,
  List<ModelSpec> active,
) async {
  final v2 = ServiceRegistry.instance.v2Storage;
  if (v2 == null) return null;
  final role = installationRoleOf(spec);
  final slot = slotOf(spec);
  for (final model in active) {
    if (installationRoleOf(model) != role || slotOf(model) != slot) continue;
    final id = await v2.installationOf(model);
    if (id != null) return (model: model, installationId: id);
  }
  return null;
}

/// Makes [spec] active when [activate] (then [release] runs), and removes
/// the installations [draft] replaces (7.5). When it replaces [replacing],
/// another installation of its slot, both run inside the removal of the
/// role's cache (Q3, new first): the model the cache built from the old
/// installation is closed before its files go, and none is built meanwhile.
Future<void> activateReplacing(
  ModelFileManager manager,
  ModelSpec spec, {
  required InstallationDraft? draft,
  required ActiveOfSlot? replacing,
  bool activate = true,
  CopyRelease? release,
}) async {
  Future<void> activateAndRemove() async {
    if (activate) {
      await activateInstalledModel(manager, spec);
      await release?.run(manager, spec);
    }
    if (draft != null) {
      await removeReplacedBy(draft, active: () => activeModelsOf(manager));
    }
  }

  // An inference install with activate false never replaces the active
  // model of its slot: it is refused before (`_keepingActiveModelV2`).
  final removal =
      draft != null &&
          replacing != null &&
          replacing.installationId != draft.installationId
      ? _cacheRemovalOf(spec)
      : null;
  if (removal == null) return activateAndRemove();
  await removal({
    for (final f in replacing!.model.files) f.filename,
  }, activateAndRemove);
}

/// The removal of the shell's cache for [spec]'s role, or null when it
/// keeps none.
Future<void> Function(Set<String> names, Future<void> Function() remove)?
_cacheRemovalOf(ModelSpec spec) {
  final shell = FlutterEdgeAiPlugin.instance;
  switch (spec) {
    case InferenceModelSpec():
      return inferenceModelCacheOf(shell)?.closeForRemovalOfAny;
    case EmbeddingModelSpec():
      final cache = embedderCacheOf(shell);
      if (cache == null) return null;
      return (names, remove) =>
          cache.closeForRemovalOfFiles(names, remove, label: spec.name);
    case SttModelSpec():
      return sttRemovalOf(shell);
    case TtsModelSpec():
      return ttsRemovalOf(shell);
  }
  return null;
}
