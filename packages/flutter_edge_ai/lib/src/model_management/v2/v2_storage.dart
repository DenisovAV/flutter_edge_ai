/// What a `ServiceRegistry` holds of install storage v2: web-safe, so the
/// registry names it on every platform; only native platforms have one.
library;

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show PinnedInstallation;
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Install storage v2 of one registry (PR 2: native network and asset
/// installs).
abstract interface class V2Storage {
  /// The records core reads: every installed manifest's files, then the 2.8
  /// records.
  ModelRepository get records;

  /// What [spec] installs as under install storage v2, or null when it stays
  /// on the 2.8 path: any file of it from neither the network nor an asset
  /// (a `fromFile` or bundled one), or a built-in OS model. Throws
  /// [ModelStorageException] for a network or asset spec it cannot hold: a
  /// name ending in `.part`, a newer release's record of a name, and on
  /// Windows a name Windows cannot hold or a path of 260 characters or
  /// more.
  Future<InstallationDraft?> draftFor(ModelSpec spec);

  /// Where each file of [spec]'s own installation is (by file name), when
  /// that installation is installed; null otherwise. Another installation
  /// may answer for one of its names in [records].
  Future<Map<String, String>?> filesOf(ModelSpec spec);

  /// The files of [draft] an install would not transfer now, with their
  /// sizes (`V2Install.readyFiles`), for progress; a file of another size
  /// than [expectedSizes] gives is not ready.
  Future<Map<String, int>> readyFiles(
    InstallationDraft draft, {
    Map<String, int> expectedSizes,
  });

  /// Installs [draft] (`V2Install.install`).
  Future<InstallationManifest> install(
    InstallationDraft draft, {
    Map<String, int> expectedSizes,
    Map<String, String> expectedSha256,
    List<ModelSpec> active,
    bool activates,
    String? token,
    CancelToken? cancelToken,
    List<void Function(int percent)?> progress,
  });

  /// After [draft] is published, and made active when asked: the
  /// installations of its role it replaces (same main file, directory or
  /// voice type, another source, published before it) go, manifest and
  /// files (7.5, new first), but one a model [active] gives right before
  /// the delete reads; and so do the
  /// 2.8 records of its names, with core's copies: a name is either 2.8 or
  /// install storage v2. Nothing when [draft] is no longer installed. Never
  /// throws for what it cannot remove: it says so in release builds. A lane
  /// step.
  Future<void> removeReplaced(
    InstallationDraft draft, {
    List<ModelSpec> Function()? active,
  });

  /// Before [spec] installs on the 2.8 path (`fromFile`, bundled): the
  /// installations of its slot (role and main file, directory or voice
  /// type) listing one of its names are uninstalled whole. Throws
  /// [StateError], having changed nothing, when one of its names is
  /// another model's (another role, or another slot). A lane step.
  Future<void> clearFor(ModelSpec spec);

  /// Uninstalls [spec]'s own installation, manifest and directory (its
  /// bytes are left while an install of it runs), and no other: the names
  /// of its files, empty when it has none. A lane step, joined from one.
  Future<Set<String>> uninstall(ModelSpec spec);

  /// The id of [spec]'s own installed installation, by its sources or its
  /// files' paths (not by name records: a spec the 2.8 path installed has
  /// none); null when it has none. What an active identity names.
  Future<String?> installationOf(ModelSpec spec);

  /// The one installed installation of [role] listing every one of [names],
  /// or null when none or several do, or a 2.8 record of one of the names
  /// names another source: what an active identity that names no
  /// installation is restored from once its names are install storage v2's
  /// (PR 2c).
  Future<String?> installationListing(String role, List<String> names);

  /// The 2.8 record of [name], which [records] hides behind an
  /// installation of the name: another model's kept beside it (PR 2c).
  Future<ModelInfo?> legacyRecordOf(String name);

  /// Forgets the 2.8 record of [name] with core's copy (`forgetLegacyName`'s
  /// rules), and no installation's file. A lane step, joined from one.
  Future<void> forgetLegacyRecord(String name);

  /// The files of the installed installation [installationId], each name to
  /// its path; null when it is not installed.
  Future<Map<String, String>?> filesOfInstallation(String installationId);

  /// The source each file of the installed installation [installationId]
  /// came from; null when it is not installed.
  Future<Map<String, ModelSource>?> sourcesOfInstallation(
    String installationId,
  );

  /// Every own installation's manifest (installed or damaged), each read
  /// once: what `listInstallations` lists, and what an activation or an
  /// uninstall by id finds.
  Future<List<InstallationManifest>> manifests();

  /// What is stored under [installationId]: this release's manifest, a later
  /// release's, one this release cannot read, or null.
  Future<StoredManifest?> storedManifest(String installationId);

  /// Uninstalls the installation [installationId] whole, manifest and
  /// directory, whatever its files still are (one `uninstallModel` of a file
  /// trimmed); false when it is not installed. A lane step, joined from one.
  Future<bool> uninstallInstallation(String installationId);

  /// Publishes the fileless installation of [spec], a built-in OS model
  /// ([InstallationDraft.fileless]: `files: []`), unless it is installed
  /// already; [catalog] pins it as a catalog install pins its files (13.3).
  /// The carrier is the slot, so every other own installation of the
  /// carrier goes after it (new first). A later release's installation of
  /// the carrier holds the slot: nothing is written, and false is returned.
  /// A lane step, joined from one.
  Future<bool> publishFileless(
    ModelSpec spec, {
    ({String name, String variant})? catalog,
  });

  /// The catalog pin of [spec]'s installed installation (design 13), or
  /// null when it has none (an app's own install, a 2.8 one).
  ///
  /// [forLoad] is a load's: an installation of [spec] whose manifest cannot
  /// be read (corrupt, or a later release's), or a root that cannot be
  /// opened, is a [StateError] instead of "no pin", since the model would
  /// otherwise run on a provider its pin may not allow.
  Future<PinnedInstallation?> pinOf(ModelSpec spec, {bool forLoad = false});

  /// The ids of the own built-in installations of the carrier [name] (an
  /// uninstall removes these and no other); throws [ModelStorageException]
  /// when a later release's installation has it, and says one this release
  /// cannot read in release builds (it is kept). A lane step: an install of
  /// the carrier queued before it is seen.
  Future<Set<String>> checkFilelessUninstall(String name);

  /// Uninstalls the built-in installations [installationIds] that are still
  /// installed, after [before] (given those ids) has run in the same lane
  /// step: an installation published meanwhile under the carrier is never
  /// one of them. Returns the ids removed, none when nothing was left. A
  /// lane step, joined from one.
  Future<Set<String>> uninstallFileless(
    Set<String> installationIds, {
    Future<void> Function(Set<String> present)? before,
  });

  /// Decision F before the active models are restored
  /// (`dropUninstalledInstalls`): a lane step.
  Future<void> dropUninstalled();

  /// Recovery at start (`recoverV2Installs`): its deletes are a lane step.
  Future<void> recover();
}
