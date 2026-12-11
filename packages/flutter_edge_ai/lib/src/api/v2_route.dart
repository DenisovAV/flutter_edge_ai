// Web-safe: on the web the registry holds no install storage v2, and each
// call here returns at once.

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/catalog/model_catalog.dart'
    show
        CatalogVariant,
        DecisionVariant,
        EmbedderVariant,
        InferenceVariant,
        ModelCatalogSource,
        SttVariant,
        TtsVariant;
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/stt_registry.dart';
import 'package:flutter_edge_ai/src/registry/tts_registry.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show FileExpectation, activeModelsOf;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart' show FileSource;
import 'package:flutter_edge_ai/src/embedding/embedder_cache.dart'
    show embedderCacheOf;
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/lifecycle/inference_model_cache.dart'
    show inferenceModelCacheOf;
import 'package:flutter_edge_ai/src/lifecycle/slot_model_cache.dart'
    show decisionRemovalOf, imageGenRemovalOf, sttRemovalOf, ttsRemovalOf;
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/model_management/active_image_gen_identity.dart'
    show ActiveImageGenIdentityRecord;
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart'
    show ActiveEmbeddingIdentityRecord;
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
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
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show PinnedInstallation, providerThatLoaded, providerUnderPin;

/// Before any byte of a catalog install of [spec]: [StateError] when the
/// provider of [variant]'s catalog is not registered, or is and does not
/// claim [spec]; no other provider approves it. One arm per kind of
/// variant, each asking its own role's registry ([spec] is that role's).
void refuseWithoutCatalogProvider(ModelSpec spec, CatalogVariant variant) {
  final (List<Object> claiming, List<Object> registered) = switch (variant) {
    InferenceVariant() => (
      EngineRegistry.instance.claiming(spec as InferenceModelSpec),
      EngineRegistry.instance.registered,
    ),
    EmbedderVariant() => (
      EmbeddingRegistry.instance.claiming(spec as EmbeddingModelSpec),
      EmbeddingRegistry.instance.registered,
    ),
    SttVariant() => (
      SttRegistry.instance.claiming(spec as SttModelSpec),
      SttRegistry.instance.registered,
    ),
    TtsVariant() => (
      TtsRegistry.instance.claiming(spec as TtsModelSpec),
      TtsRegistry.instance.registered,
    ),
    DecisionVariant() => (
      DecisionModelRegistry.instance.claiming(spec as DecisionModelSpec),
      DecisionModelRegistry.instance.registered,
    ),
  };
  bool ofCatalog(Object provider) =>
      provider is ModelCatalogSource &&
      provider.modelCatalog.name == variant.catalogName;
  if (claiming.any(ofCatalog)) return;
  final declines = registered.any(ofCatalog);
  throw StateError(
    '${spec.name} installs only with ${variant.catalogName}\'s provider '
    '(${variant.id}), which '
    '${declines ? 'is registered but declines this model' : 'is not registered: add it to FlutterEdgeAi.initialize'}'
    '. Nothing was downloaded.',
  );
}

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
/// [catalog] is the variant a `fromCatalog` install installs: its
/// installation is pinned to that catalog's provider (design 13).
Future<InstallationDraft?> installThroughV2(
  ModelSpec spec, {
  required Map<String, FileExpectation> expected,
  required List<ModelSpec> active,
  bool activates = true,
  String? token,
  CancelToken? cancelToken,
  List<void Function(int percent)?> progress = const [],
  Future<void> Function(Map<String, int> ready)? beforeInstalling,
  CatalogVariant? catalog,
}) async {
  if (catalog != null) refuseWithoutCatalogProvider(spec, catalog);
  final v2 = ServiceRegistry.instance.v2Storage;
  if (v2 == null) return null;
  final unpinned = await v2.draftFor(spec);
  if (unpinned == null) return null;
  // A catalog install records its catalog: only its provider runs it (13).
  final draft = catalog == null
      ? unpinned
      : unpinned.fromCatalog((name: catalog.catalogName, variant: catalog.id));
  final expectedSizes = {
    for (final MapEntry(key: name, value: e) in expected.entries) name: ?e.size,
  };
  if (beforeInstalling != null) {
    await beforeInstalling(
      await v2.readyFiles(draft, expectedSizes: expectedSizes),
    );
  }
  final before = catalog == null ? null : await v2.pinOf(spec);
  await v2.install(
    draft,
    expectedSizes: expectedSizes,
    active: active,
    activates: activates,
    token: token,
    cancelToken: cancelToken,
    progress: progress,
  );
  if (catalog != null) await closeRepinned(spec, before, catalog.catalogName);
  return draft;
}

/// After a catalog install of [spec] read [before] as its installation's
/// pin: when it is pinned to [catalogName]'s catalog now, another catalog
/// than before (an unpinned installation included), the model the
/// role's cache built from its files, by the provider the old pin chose, is
/// closed, so the next one is built by the pinned catalog's (13.3).
Future<void> closeRepinned(
  ModelSpec spec,
  PinnedInstallation? before,
  String catalogName,
) async {
  if (before?.pin.name == catalogName) return;
  // Pinned now: a later release's installation of it keeps its own, and
  // the install writes none.
  final after = await ServiceRegistry.instance.v2Storage?.pinOf(spec);
  if (after?.pin.name != catalogName) return;
  // The provider the old pin chose runs it under the new one too: its
  // model stays.
  final was = providerThatLoaded(spec);
  if (was != null && identical(was, providerUnderPin(spec, after))) return;
  // A built-in OS model reads no file: the cache knows it by its carrier.
  if (spec is InferenceModelSpec && readsNoFile(spec)) {
    final carrier = filelessCarrier(spec);
    await inferenceModelCacheOf(
      FlutterEdgeAiPlugin.instance,
    )?.closeForRemovalWhere(
      (identity) =>
          readsNoFile(identity.spec) &&
          filelessCarrier(identity.spec) == carrier,
      () async {},
    );
    return;
  }
  await _cacheRemovalOf(
    spec,
  )?.call({for (final f in spec.files) f.filename}, () async {});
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

/// Makes [spec] active when [activate] (then [release] runs), and removes
/// the installations [draft] replaces (7.5). When [spec] replaces the active
/// model of its own slot (its role and main path; a voice by its type),
/// whatever installed it, both run inside the removal of the role's cache
/// (Q3, new first): the model the cache built from it is closed before its
/// files go, and none is built meanwhile.
///
/// [guard] runs in the activation's lane step, before anything changes
/// (an activation by id re-checks its installation there).
///
/// Throws [StateError] when that removal fails before [spec] is active (the
/// old model's close runs past its deadline): [spec] is installed but not
/// active, and the old model stays active; calling install() again makes
/// it active without a download.
Future<void> activateReplacing(
  ModelFileManager manager,
  ModelSpec spec, {
  required InstallationDraft? draft,
  bool activate = true,
  CopyRelease? release,
  Future<void> Function()? guard,
}) async {
  // Whether the removal got as far as running this: an error from inside
  // it is the activation's or the removal's own, passed on unchanged.
  var entered = false;
  Future<void> activateAndRemove() async {
    entered = true;
    if (activate) {
      await activateInstalledModel(manager, spec, guard: guard);
      await release?.run(manager, spec);
    }
    if (draft != null) {
      await removeReplacedBy(draft, active: () => activeModelsOf(manager));
    }
  }

  final replaced = activate && draft != null
      ? await _activeOfSlot(manager, spec, draft)
      : null;
  final removal = replaced == null ? null : _cacheRemovalOf(spec);
  if (removal == null) return activateAndRemove();
  try {
    await removal({
      for (final f in replaced!.files) f.filename,
    }, activateAndRemove);
  } on Object catch (e, st) {
    if (entered) rethrow;
    Error.throwWithStackTrace(
      StateError(
        '${spec.name} is installed but not active: the model built from '
        '${replaced!.name}, which it replaces, did not close ($e). '
        '${replaced.name} stays active; call install() again to make '
        '${spec.name} active, without a download.',
      ),
      st,
    );
  }
}

/// The active model of [spec]'s own slot that [draft] replaces, whatever
/// installed it (an install storage v2 installation or the 2.8 path), or
/// null; not [draft]'s own installation, installed again.
///
/// Which installation the active model is comes from its active identity,
/// which an activation names it in (absent for a 2.8-path install), not from
/// its sources: a network spec the 2.8 path installed has the sources of the
/// installation [draft] now publishes, and reads its own 2.8 copy.
Future<ModelSpec?> _activeOfSlot(
  ModelFileManager manager,
  ModelSpec spec,
  InstallationDraft draft,
) async {
  final role = installationRoleOf(spec);
  final slot = slotOf(spec);
  for (final model in activeModelsOf(manager)) {
    if (installationRoleOf(model) != role || slotOf(model) != slot) continue;
    if (await _activeInstallationIdOf(model) == draft.installationId) {
      continue;
    }
    return model;
  }
  return null;
}

/// Whether [spec]'s installed installation is the active model of its
/// role: the role's active identity names it, or the active model reads its
/// files (restored from it by name, C2, with no id written). Stable across
/// a restart, which rebuilds the active spec from its files.
Future<bool> isActiveInstallation(
  ModelFileManager manager,
  ModelSpec spec,
) async {
  final v2 = ServiceRegistry.instance.v2Storage;
  final id = await v2?.installationOf(spec);
  if (id == null) return false;
  if (await _activeInstallationIdOf(spec) == id) return true;
  final paths = {...?(await v2!.filesOfInstallation(id))?.values};
  final role = installationRoleOf(spec);
  return activeModelsOf(manager).any(
    (m) =>
        installationRoleOf(m) == role &&
        m.files.any(
          (f) => switch (f.source) {
            FileSource(:final path) => paths.contains(path),
            _ => false,
          },
        ),
  );
}

/// The installation the active identity of [model]'s role names, or null
/// (none, or one the 2.8 path installed).
Future<String?> _activeInstallationIdOf(ModelSpec model) =>
    activeInstallationIdOfRole(model.type);

/// The installation the active identity of [role] names, or null (none, or
/// one the 2.8 path installed).
Future<String?> activeInstallationIdOfRole(ModelManagementType role) async {
  final prefs = await SharedPreferences.getInstance();
  String? field(ActiveIdentityKind kind) => ActiveIdentityStore.read(
    prefs,
    kind,
  )?[PreferencesKeys.activeInstallationId];
  return switch (role) {
    ModelManagementType.inference => field(ActiveIdentityKind.inference),
    ModelManagementType.stt => field(ActiveIdentityKind.stt),
    ModelManagementType.tts => field(ActiveIdentityKind.tts),
    ModelManagementType.decision => field(ActiveIdentityKind.decision),
    ModelManagementType.custom => null,
    ModelManagementType.embedding => ActiveEmbeddingIdentityRecord.tryDecode(
      prefs.getString(PreferencesKeys.activeEmbeddingIdentityRecord),
    )?.installationId,
    ModelManagementType.imageGen => ActiveImageGenIdentityRecord.tryDecode(
      prefs.getString(PreferencesKeys.activeImageGenIdentityRecord),
    )?.installationId,
  };
}

/// The removal of the shell's cache for [spec]'s role, or null when it
/// keeps none.
Future<void> Function(Set<String> names, Future<void> Function() remove)?
_cacheRemovalOf(ModelSpec spec) => cacheRemovalOf(spec.type, label: spec.name);

/// The removal of the shell's cache of [role]: it closes the model it built
/// from any of the files `names`, then runs `remove`; null when it keeps
/// none. [label] names the model in its messages.
Future<void> Function(Set<String> names, Future<void> Function() remove)?
cacheRemovalOf(ModelManagementType role, {required String label}) {
  final shell = FlutterEdgeAiPlugin.instance;
  switch (role) {
    case ModelManagementType.inference:
      return inferenceModelCacheOf(shell)?.closeForRemovalOfAny;
    case ModelManagementType.embedding:
      final cache = embedderCacheOf(shell);
      if (cache == null) return null;
      return (names, remove) =>
          cache.closeForRemovalOfFiles(names, remove, label: label);
    case ModelManagementType.stt:
      return sttRemovalOf(shell);
    case ModelManagementType.tts:
      return ttsRemovalOf(shell);
    case ModelManagementType.decision:
      return decisionRemovalOf(shell);
    case ModelManagementType.custom:
      // No engine of core reads a custom model.
      return null;
    case ModelManagementType.imageGen:
      return imageGenRemovalOf(shell);
  }
}
