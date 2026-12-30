/// Installations by id (install storage v2, PR 6; design 14.1, 14.2):
/// [InstallationInfo], the listing, and activation by id.
library;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart';
import 'package:flutter_edge_ai/src/model_management/image_gen_slot.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeOfRoleType;
import 'package:flutter_edge_ai/src/api/v2_route.dart'
    show activateReplacing, activeInstallationIdOfRole;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart' show FileSource;
import 'package:flutter_edge_ai/src/model_management/utils/local_file.dart'
    show appFileLocationNow;
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/model.dart' show ModelFileType;
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show legacyInstallationId;
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart'
    show
        InstallationDraft,
        filelessCarrier,
        filelessCarrierOf,
        ManifestFileMissing,
        installationRoleOf,
        specOfManifest;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show foreignRecordMessage;
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show ModelInfo;

/// One installation of a model, as `FlutterEdgeAi.listInstallations` lists
/// it: what its id names. Not constructed by apps.
final class InstallationInfo {
  InstallationInfo._({
    required this.installationId,
    required this.role,
    required this.displayName,
    required this.catalogVariant,
    required this.state,
    required this.isActive,
    required List<String> files,
    required this.sizeBytes,
  }) : files = List.unmodifiable(files);

  /// Its id: what `activateModel`, `activateEmbedder`, `activateStt`,
  /// `activateTts`, `uninstallModel` and the role uninstalls take, and what
  /// the install result's `installationId` returned. The same model
  /// installed from the same sources has the same id on every start.
  final String installationId;

  /// Its kind of model.
  final ModelManagementType role;

  /// Its name: the `modelId` its install returned.
  final String displayName;

  /// The id of the catalog variant it was installed from (`fromCatalog`):
  /// only that catalog's provider runs it. Null for any other install, and
  /// on the web, which keeps no pin.
  final String? catalogVariant;

  /// Its state.
  final InstallationState state;

  /// Whether it is the active model of its [role].
  final bool isActive;

  /// The names of its files: none for a built-in OS model, which the
  /// operating system provides.
  final List<String> files;

  /// Its files' size in bytes; null when it has no files (a built-in model)
  /// or the size is not recorded. On the web the size is recorded only for
  /// an install in OPFS (`WebStorageMode.streaming`) from 2.9.7 on: an
  /// install in the Cache API (`WebStorageMode.cacheApi`), in memory
  /// (`WebStorageMode.none`), or in OPFS by an earlier release reports null.
  final int? sizeBytes;

  @override
  String toString() =>
      'InstallationInfo($installationId, ${role.name}, $displayName, '
      '${state.name}${isActive ? ', active' : ''})';
}

/// `FlutterEdgeAi.listInstallations`: every installation of [type], or of
/// every role, ordered by name, then id. A model with no manifest (the 2.8
/// path's, an earlier release's, every web install) is one [legacy
/// entry](InstallationState.legacy) per install record, and the active
/// built-in or web ONNX model with none is one with no file.
Future<List<InstallationInfo>> listInstallationsOf({
  ModelManagementType? type,
}) async {
  final manager = FlutterEdgeAiPlugin.instance.modelManager;
  await manager.ensureInitialized();
  // One snapshot, read in one lane step: no install, uninstall or
  // activation changes it half-way.
  return ServiceRegistry.instance.lifecycleLane.runOrJoin(
    () => _listInstallations(manager, type),
  );
}

Future<List<InstallationInfo>> _listInstallations(
  ModelFileManager manager,
  ModelManagementType? type,
) async {
  final listed = <InstallationInfo>[];
  for (final found in await _installations(manager)) {
    if (type != null && found.role != type) continue;
    final manifest = found.manifest;
    final record = found.record;
    final files = manifest != null
        ? [for (final f in manifest.files) f.path]
        : [?record?.id];
    listed.add(
      InstallationInfo._(
        installationId: installationIdOf(found),
        role: found.role,
        displayName: manifest?.displayName ?? record!.id,
        catalogVariant: manifest?.catalog?.variant,
        state: manifest == null ? InstallationState.legacy : _stateOf(manifest),
        isActive: await isActiveFound(manager, found),
        files: files,
        sizeBytes: switch ((manifest, record)) {
          (final m?, _) when m.files.isNotEmpty => m.files.fold<int>(
            0,
            (sum, f) => sum + f.sizeBytes,
          ),
          (null, final r?) when r.sizeBytes >= 0 => r.sizeBytes,
          _ => null,
        },
      ),
    );
  }
  return listed..sort(
    (a, b) => switch (a.displayName.compareTo(b.displayName)) {
      0 => a.installationId.compareTo(b.installationId),
      final order => order,
    },
  );
}

/// An installation: its manifest, or (a legacy entry of a model with
/// none) its install [record]. A model with neither (a built-in OS model or
/// ONNX on the web, one an earlier release made active) is no installation:
/// not listed.
typedef FoundInstallation = ({
  ModelManagementType role,
  InstallationManifest? manifest,
  ModelInfo? record,
});

/// The id [found] is listed under.
String installationIdOf(FoundInstallation found) =>
    found.manifest?.installationId ??
    legacyInstallationId(
      role: found.record!.type.name,
      name: found.record!.id,
      source: found.record!.source,
    );

/// Every installation core knows of: each own manifest of a known role, and
/// each install record no manifest holds.
Future<List<FoundInstallation>> _installations(ModelFileManager manager) async {
  final registry = ServiceRegistry.instance;
  final v2 = registry.v2Storage;
  final manifests = await v2?.manifests() ?? const <InstallationManifest>[];
  // The records the app sees: one an installation of the same name hides
  // (another model kept beside it) is listed once that installation is gone.
  final records = await registry.modelRepository.listInstalled();
  return [
    for (final manifest in manifests)
      if (_roleOf(manifest) case final role?)
        (role: role, manifest: manifest, record: null),
    for (final record in records)
      if (record.v2Path == null)
        if (ModelManagementType.values
                .where((r) => r.name == record.type.name)
                .firstOrNull
            case final role?)
          (role: role, manifest: null, record: record),
  ];
}

final _installedIds = Expando<String>('installationId');

/// [result] of installing [spec], its installation id recorded once, when
/// the install ends: the published [draft]'s, a built-in
/// model's, the installation a `fromFile` of its own paths is, or the
/// legacy entry of its main file. None for a built-in or ONNX model on the
/// web, which is no installation.
Future<R> withInstallationId<R extends Object>(
  R result,
  ModelSpec spec, {
  InstallationDraft? draft,
}) async {
  final String? id;
  if (draft != null) {
    id = draft.installationId;
  } else if (_noInstallationOnTheWeb(spec)) {
    id = null;
  } else if (spec case InferenceModelSpec(fileType: ModelFileType.builtIn)
      when ServiceRegistry.instance.v2Storage != null) {
    // Its own installation, whatever file a record names like its carrier.
    id = InstallationDraft.fileless(spec).installationId;
  } else {
    id = await currentInstallationId(spec);
  }
  if (id != null) _installedIds[result] = id;
  return result;
}

/// The id `listInstallations` shows for [spec] now: its installation's
/// (install storage v2), else the legacy entry of its kept record (a
/// `fromFile` path recorded in an earlier iOS container, or a bundled file,
/// stays as recorded, whatever path a restart restores), else computed
/// from [spec] ([installationIdOfInstalled]). What a provider gets at load
/// and what an install reports, for every role.
Future<String> currentInstallationId(ModelSpec spec) async {
  final registry = ServiceRegistry.instance;
  final main = spec.files.first;
  return await registry.v2Storage?.installationOf(spec) ??
      switch (await registry.modelRepository.loadModel(main.filename)) {
        final record? => legacyInstallationId(
          role: installationRoleOf(spec),
          name: record.id,
          source: record.source,
        ),
        null => installationIdOfInstalled(spec),
      };
}

/// The id [result] reports (`installationId`): the one recorded when it was
/// installed, else (a result the app built) as [installationIdOfInstalled]
/// computes it.
String installationIdOfResult(Object result, ModelSpec spec) =>
    _installedIds[result] ?? installationIdOfInstalled(spec);

bool _noInstallationOnTheWeb(ModelSpec spec) =>
    kIsWeb &&
    spec is InferenceModelSpec &&
    (spec.fileType == ModelFileType.builtIn ||
        spec.fileType == ModelFileType.onnx);

/// The id of [spec]'s installation as it is installed now: its
/// installation's, built-in OS models' included; for a model with no
/// manifest (the 2.8 path, the web), the legacy entry of its main file.
/// A built-in or ONNX model on the web has no installation: a
/// [StateError].
String installationIdOfInstalled(ModelSpec spec) {
  // The web, not the absence of install storage v2 (a native 2.8 path).
  if (_noInstallationOnTheWeb(spec)) {
    throw StateError(
      '${spec.name} is a ${(spec as InferenceModelSpec).fileType.name} model '
      'on the web, which has no installation: listInstallations does not '
      'list it, and no id activates or uninstalls it.',
    );
  }
  final native = ServiceRegistry.instance.v2Storage != null;
  if (spec case InferenceModelSpec(fileType: ModelFileType.builtIn)
      when native) {
    return InstallationDraft.fileless(spec).installationId;
  }
  if (native) {
    try {
      return InstallationDraft.of(spec).installationId;
    } on UnsupportedError {
      // A source install storage v2 does not install from: a legacy entry.
    }
  }
  final main = spec.files.first;
  return legacyInstallationId(
    role: installationRoleOf(spec),
    name: main.filename,
    source: main.source,
  );
}

/// The installation [installationId] of [role], for an activation or an
/// uninstall by id named [call]: [ArgumentError] when it is unknown or of
/// another role.
Future<FoundInstallation> installationOfRole(
  String installationId,
  ModelManagementType role, {
  required String call,
}) async {
  final manager = FlutterEdgeAiPlugin.instance.modelManager;
  await manager.ensureInitialized();
  final found = (await _installations(manager))
      .where((f) => installationIdOf(f) == installationId)
      .firstOrNull;
  if (found == null) {
    // One this release does not list.
    switch (await ServiceRegistry.instance.v2Storage?.storedManifest(
      installationId,
    )) {
      case ForeignManifest():
        throw ModelStorageException(
          foreignRecordMessage(installationId),
          null,
          call,
        );
      case CorruptManifest(:final reason):
        throw StateError(
          'Installation $installationId cannot be read ($reason); it is '
          'kept, with its files. Install the model again to replace it.',
        );
      case OwnManifest() || null:
        break;
    }
    throw ArgumentError.value(
      installationId,
      'installationId',
      'no installation has this id (listInstallations lists them)',
    );
  }
  if (found.role != role) {
    throw ArgumentError.value(
      installationId,
      'installationId',
      'is a ${found.role.name} installation, which $call does not take',
    );
  }
  return found;
}

/// Makes the installation [installationId] of [role] the active model of
/// its role ([call] names the method for the errors): [ArgumentError] for an
/// unknown id, one of another role, or a legacy entry (no manifest: install
/// it again with `install()` to make it active); [StateError] for one that
/// is not installed (damaged, or being uninstalled).
Future<void> activateInstallation(
  String installationId,
  ModelManagementType role, {
  required String call,
}) async {
  final found = await installationOfRole(installationId, role, call: call);
  final manifest = found.manifest;
  if (manifest == null) {
    throw ArgumentError.value(
      installationId,
      'installationId',
      'is ${found.record!.id}, installed by an earlier release, by '
          'fromFile or fromBundled, or on the web, which $call does not make '
          'active by its id: install it with install(), which makes it active',
    );
  }
  final state = _stateOf(manifest);
  if (state != InstallationState.installed) {
    throw StateError(
      '${manifest.displayName} (installation $installationId) is '
      '${state.name}, so it is not made active: install it again.',
    );
  }
  final spec = specOfManifest(manifest);
  // As an install activates it: the active model of its slot (its file
  // under another model type) is replaced.
  await activateReplacing(
    FlutterEdgeAiPlugin.instance.modelManager,
    spec,
    draft: filelessCarrierOf(manifest) == null
        ? InstallationDraft.of(spec)
        : null,
    // In the activation's lane step: an uninstall or a reinstall of it that
    // took the lane first leaves nothing to make active.
    guard: () async {
      final now = (await ServiceRegistry.instance.v2Storage?.manifests())
          ?.where((m) => m.installationId == installationId)
          .firstOrNull;
      if (now == null ||
          now.rev != manifest.rev ||
          now.state != InstallationState.installed) {
        throw StateError(
          '${manifest.displayName} (installation $installationId) was '
          'uninstalled or installed again while it was being made active, '
          'so nothing was made active.',
        );
      }
    },
  );
}

/// Whether [found] is the active model of its role.
Future<bool> isActiveFound(
  ModelFileManager manager,
  FoundInstallation found,
) async {
  if (found.manifest case final manifest?) return _isActive(manager, manifest);
  return _readsActive(manager, found.role, found.record!.id);
}

/// Whether the active model of [role] reads the file [name].
bool _readsActive(
  ModelFileManager manager,
  ModelManagementType role,
  String name,
) {
  final active = switch (role) {
    ModelManagementType.inference => manager.activeInferenceModel,
    ModelManagementType.embedding => manager.activeEmbeddingModel,
    ModelManagementType.stt => manager.activeSttModel,
    ModelManagementType.tts => manager.activeTtsModel,
    ModelManagementType.decision => activeDecisionModelOf(manager),
    ModelManagementType.custom => null,
    ModelManagementType.imageGen => activeImageGenModelOf(manager),
  };
  return active != null &&
      !readsNoFile(active) &&
      active.files.any((f) => f.filename == name);
}

/// [manifest]'s state as `listInstallations` reports it (see [_stateOf]).
InstallationState installationStateOf(InstallationManifest manifest) =>
    _stateOf(manifest);

/// [manifest]'s state as reported: an installed one that one
/// `uninstallModel` of a file trimmed of a file its model needs is damaged;
/// installing it again repairs it. One that cannot be
/// rebuilt for another reason is listed as it is, the reason said once in
/// release builds; its activation throws it.
InstallationState _stateOf(InstallationManifest manifest) {
  if (manifest.state != InstallationState.installed) return manifest.state;
  try {
    specOfManifest(manifest);
  } on ManifestFileMissing {
    return InstallationState.damaged;
  } on StateError catch (e) {
    if (_unreadableSaid.add(manifest.installationId)) {
      warnInRelease('Install storage: ${e.message}');
    }
  }
  return manifest.state;
}

/// The installations whose manifest [_stateOf] said it cannot rebuild.
final _unreadableSaid = <String>{};

ModelManagementType? _roleOf(InstallationManifest manifest) =>
    ModelManagementType.values
        .where((r) => r.name == manifest.role)
        .firstOrNull;

/// Whether [manifest]'s installation is the active model of its role: by
/// its carrier for a built-in OS model, else as an install's result tells.
Future<bool> _isActive(
  ModelFileManager manager,
  InstallationManifest manifest,
) async {
  if (filelessCarrierOf(manifest) case final carrier?) {
    return switch (manager.activeInferenceModel) {
      final InferenceModelSpec active
          when active.fileType == ModelFileType.builtIn =>
        filelessCarrier(active) == carrier,
      _ => false,
    };
  }
  // By its id, never by a spec rebuilt from it: one that cannot be rebuilt
  // may still be the active model.
  final role = _roleOf(manifest);
  final active = role == null ? null : activeOfRoleType(manager, role);
  if (active == null) return false;
  final id = manifest.installationId;
  if (await activeInstallationIdOfRole(role!) == id) return true;
  // Restored by its files' paths, no id written (C2).
  final paths = {
    ...?(await ServiceRegistry.instance.v2Storage?.filesOfInstallation(id))
        ?.values,
  };
  return active.files.any(
    (f) => switch (f.source) {
      FileSource(:final path) => paths.contains(path),
      _ => false,
    },
  );
}

/// The installed custom model [name], or null: its installation's
/// manifest, else the install records of its files, recorded under
/// [customRecordPrefix] (`fromFile`, `fromBundled`, the web).
Future<CustomModelSpec?> installedCustomSpec(String name) async {
  checkCustomModelName(name);
  final found = await _installations(FlutterEdgeAiPlugin.instance.modelManager);
  for (final f in found) {
    if (f.role == ModelManagementType.custom &&
        f.manifest?.identity?['name'] == name) {
      return specOfManifest(f.manifest!) as CustomModelSpec;
    }
  }
  final prefix = customRecordPrefix(name);
  final files = [
    for (final f in found)
      if (f.role == ModelManagementType.custom &&
          f.record != null &&
          f.record!.id.startsWith(prefix))
        CustomModelFile(
          // A file the app picked, where it is now: on iOS an app update
          // moves the data container its recorded path is in.
          source: switch (f.record!.source) {
            FileSource(:final path) => FileSource(
              await appFileLocationNow(path),
            ),
            final other => other,
          },
          modelName: name,
          name: f.record!.id.substring(prefix.length),
        ),
  ];
  return files.isEmpty ? null : CustomModelSpec(name: name, files: files);
}
