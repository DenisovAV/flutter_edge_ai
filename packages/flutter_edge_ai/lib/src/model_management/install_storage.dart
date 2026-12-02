/// Install storage v2, as far as 2.9.0's first PR takes it: the manifests of
/// the four old roles, kept by migration, reconciliation and the bookkeeping
/// after every mutation, all in the lifecycle lane (design 7.0, 8, 10).
///
/// The four old roles still install into the legacy storage root with a 2.8
/// flat record. Each installation also gets a manifest in the adopted form:
/// `legacy:` artifacts (or `app:`, `bundle:`, web locations) and the image of
/// each 2.8 record. Nothing reads the manifests for a decision yet; installs,
/// removals and activations behave as in 2.8.
///
/// Bookkeeping never fails an app's call: a failure is said in every build
/// and the next start reconciles. The one exception is a record's deletion,
/// whose manifest change goes first and stops the deletion when it fails
/// (a deletion past a stale manifest could bring the record back).
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/manifest_builders.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:meta/meta.dart';

/// How core's tests hold install storage to its bookkeeping (design 18.1).
@visibleForTesting
abstract final class InstallStorageTestMode {
  /// When true, reconciliation runs in check mode after every lifecycle
  /// operation, and any finding fails the operation with a [StateError]: in
  /// normal operation the bookkeeping must leave nothing to repair. Every
  /// failure of the bookkeeping itself is rethrown instead of reported.
  static bool strict = false;
}

/// What reconciliation found to repair.
enum ReconcileFindingKind {
  /// A manifest this release cannot read, deleted.
  corruptManifest,

  /// A record rewritten from the same source; its image follows.
  recordDrift,

  /// A record rewritten from another source or at another size: the
  /// reference is detached.
  fingerprintFailed,

  /// A lost 2.8 record rebuilt from its image (core's own file, there, at
  /// the image's size).
  recordRebuilt,

  /// A reference whose record is gone and may not be rebuilt: detached.
  referenceFailed,

  /// A manifest left with no file, deleted.
  manifestDeleted,

  /// A manifest that lost a required file.
  manifestDamaged,

  /// An adopted manifest an exact one covers, deleted.
  legacySuperseded,

  /// A record no manifest named, adopted.
  recordAdopted,

  /// An active model's exact manifest, written.
  activeAdopted,

  /// A Q4 holder, written.
  holderAdded,

  /// One item that could not be handled; retried at the next start.
  itemFailed;

  /// Whether it removed or brought back something: said in every build.
  bool get isDestructive => switch (this) {
    corruptManifest ||
    fingerprintFailed ||
    recordRebuilt ||
    referenceFailed ||
    manifestDeleted ||
    manifestDamaged ||
    legacySuperseded ||
    itemFailed => true,
    _ => false,
  };
}

/// One thing reconciliation found to repair.
final class ReconcileFinding {
  const ReconcileFinding(this.kind, this.subject);

  final ReconcileFindingKind kind;

  /// The installation id or record id it concerns.
  final String subject;

  @override
  String toString() => '${kind.name}($subject)';
}

/// See the library documentation.
final class InstallStorage {
  InstallStorage({
    required this.store,
    required this._records,
    required ArtifactLocator locator,
    required this.bytes,
    this.v2Root,
    this._macHome,
    LifecycleLane? lane,
    this.rebuildLegacyRecords = true,
  }) : manifests = InstallStateManifestStore(store),
       builder = ManifestBuilder(locator: locator),
       lane = lane ?? LifecycleLane();

  final InstallStateStore store;
  final InstallationManifestStore manifests;

  /// The 2.8 records, read and rebuilt without the bookkeeping hooks.
  final ModelRepository _records;
  final ArtifactBytes bytes;
  final V2Root? v2Root;
  final ManifestBuilder builder;
  final LifecycleLane lane;
  final Future<String?> Function()? _macHome;

  /// Whether a lost record of a `legacy:` file may be rebuilt. False on
  /// Windows, where the legacy root is shared by every app on the machine
  /// and a file there need not be this app's.
  final bool rebuildLegacyRecords;

  /// The specs of the active models, which get exact manifests. Set by the
  /// model manager.
  List<ModelSpec> Function() activeSpecs = _none;
  static List<ModelSpec> _none() => const [];

  bool _started = false;
  bool _degraded = false;
  bool _skipSaid = false;
  Future<_Outcome<List<ReconcileFinding>>>? _starting;

  /// Whether [startUp] has completed: the hooks run only then.
  bool get started => _started;

  /// Whether [startUp] has been tried, successfully or not.
  bool get startAttempted => _starting != null;

  /// Whether [startUp] failed this session: the hooks are skipped until the
  /// next start, which migrates and reconciles again.
  bool get degraded => _degraded;

  /// [InstallStorageTestMode.strict], for core's other storage code: a
  /// failure it would only report is rethrown in a strict test.
  static bool get strictTestMode => InstallStorageTestMode.strict;

  bool _retired = false;

  /// Whether [retire] was called: its registry was reset or disposed.
  bool get retired => _retired;

  /// Called by `ServiceRegistry.reset()`: this storage's registry is gone,
  /// and the next one has its own storage and lane. From now on every hook
  /// skips, [recordDeleting] included, as when [degraded], and a step
  /// queued on this lane and not yet started does nothing; only a step
  /// already running can overlap the new storage's.
  void retire() => _retired = true;

  /// Opens the store and the v2 root, migrates a store whose marker lacks a
  /// step, then reconciles (design 5.3, 10.1, 10.3). Runs once per instance
  /// (once per session); a second call answers the first one's findings.
  ///
  /// Never throws outside strict test mode: a failure is said in every
  /// build, the storage is [degraded] for the session, and initialize goes
  /// on (#314).

  Future<List<ReconcileFinding>> startUp() async {
    if (_startOutcome case final done?) return done.unwrap();
    if (_starting case final inFlight?) return (await inFlight).unwrap();
    final running = Completer<_Outcome<List<ReconcileFinding>>>.sync();
    _starting = running.future;
    final _Outcome<List<ReconcileFinding>> outcome;
    try {
      outcome = _Outcome(value: await _startUp());
    } catch (e, st) {
      _startOutcome = _Outcome(error: e, stackTrace: st);
      running.complete(_startOutcome);
      rethrow;
    }
    _startOutcome = outcome;
    running.complete(outcome);
    return outcome.value!;
  }

  /// How the start ended, kept so a later caller is answered directly and
  /// never awaits a future made in an earlier caller's zone, which may have
  /// stopped scheduling (a widget test's fake-async zone once it ends).
  _Outcome<List<ReconcileFinding>>? _startOutcome;

  Future<List<ReconcileFinding>> _startUp() async {
    try {
      return await lane.run('startUp', () async {
        await store.open();
        try {
          builder.macHome = await _macHome?.call();
        } catch (e) {
          // Only a non-sandboxed macOS app's own home is read here; without
          // it such a `fromFile` source is identified by its absolute path.
          edgeAiLog('[InstallStorage] home directory not read: $e');
        }
        // Nothing is written into the v2 root before PR M and PR 8b, so a
        // root that cannot be opened (before the first unlock; or an app's
        // host widget test, where path_provider and core's channel have no
        // native side) is said here and fails its first use instead.
        try {
          await v2Root?.open();
        } on V2RootException catch (e, st) {
          if (InstallStorageTestMode.strict) rethrow;
          _notice('v2 root', e, st);
        }
        final marker = await manifests.readMarker();
        final migrating = marker == null || marker.steps < migrationSteps;
        final (:findings, :complete) = await _reconcile(
          apply: true,
          migrating: migrating,
        );
        if (migrating && complete && !_retired) {
          // Last: a kill before it, or an item that failed, runs the
          // migration again at the next start, which converges on the same
          // manifests. An item of its own: a marker that cannot be written
          // leaves a session whose manifests are all reconciled as it is.
          // Accepted (review item 39): an item that fails at every start
          // (one orphan whose manifest is never writable) keeps the marker
          // unwritten, so the migration runs again at each start and says
          // itemFailed each time; every other item is handled each time.
          await _item(
            'marker',
            findings,
            () => manifests.writeMarker(
              const StoreMarker(schema: manifestSchema, steps: migrationSteps),
            ),
          );
        }
        _started = true;
        if (findings.isNotEmpty) {
          edgeAiLog('[InstallStorage] startup reconciled: $findings');
        }
        return findings;
      });
    } catch (e, st) {
      if (InstallStorageTestMode.strict) rethrow;
      _degraded = true;
      _notice('startup', e, st);
      return const <ReconcileFinding>[];
    }
  }

  /// Reconciliation in check mode: what it would repair, changing nothing.
  /// [removing]: a spec whose uninstall is under way; it may still be
  /// active until the caller clears its identity, and needs no manifest.
  Future<List<ReconcileFinding>> check({ModelSpec? removing}) => lane.run(
    'check',
    () async => (await _reconcile(
      apply: false,
      migrating: false,
      removing: removing,
    )).findings,
  );

  /// The id of [spec]'s exact manifest, read before an uninstall deletes
  /// its records: from the records its files have now, or null when another
  /// writer rewrote one from another source (4.5), when no exact manifest of
  /// [spec] names them. When a record is already gone (an uninstall that
  /// stopped part-way, retried), the exact manifest of [spec]'s role and
  /// identity, damaged by then.
  Future<String?> exactIdOf(ModelSpec spec) async {
    final byId = await _recordsById();
    if (spec.files.any((f) => !byId.containsKey(f.filename))) {
      final identity = ManifestBuilder.identityOf(spec);
      final ofSpec = {for (final f in spec.files) f.filename: f};
      // Every file it still names is one of [spec]'s, recorded (when its
      // record is left) from that file's source: never another install's
      // manifest of the same names.
      bool holdsOnlySpecFiles(InstallationManifest m) => m.files.every((f) {
        final file = ofSpec[f.path];
        if (file == null) return false;
        // The live record, or (gone already) the image the manifest keeps
        // of it: either must have been written from the spec's source.
        final record = byId[f.path] ?? _imageRecord(f);
        return record != null && builder.recordIsOf(file, record);
      });
      final candidates = [
        for (final m in await _own())
          if (!m.adopted &&
              m.role == spec.type.name &&
              m.state != InstallationState.removing &&
              _jsonEquals(m.identity, identity) &&
              holdsOnlySpecFiles(m))
            m.installationId,
      ];
      // More than one: none is taken; recordRemoved(null) settles the files.
      return candidates.length == 1 ? candidates.single : null;
    }
    return builder.recordsAreOf(spec, byId)
        ? builder.exactId(spec, byId)
        : null;
  }

  /// After [spec] became the active model of its role: its exact manifest,
  /// in state `installed`, replacing the adopted manifests of the same files.
  Future<void> recordActivated(ModelSpec spec) =>
      _hook('recordActivated', () async {
        await _writeExact(spec, await _recordsById(), const []);
      });

  /// After [spec] was uninstalled, or its uninstall stopped halfway: the
  /// manifest [installationId] goes (its exact id, read by [exactIdOf]
  /// before the records went; null when the uninstall did not complete),
  /// every manifest loses the files whose records went, and a file of
  /// [spec] kept for another model keeps a manifest.
  Future<void> recordRemoved(String? installationId, ModelSpec spec) =>
      _hook('recordRemoved', () async {
        if (installationId != null) await manifests.delete(installationId);
        final byId = await _recordsById();
        await _dropMissing(byId);
        final own = await _own();
        final orphans = [
          for (final file in spec.files)
            if (byId[file.filename] case final record?
                when !_referenced(own, record))
              record,
        ];
        if (orphans.isNotEmpty) await _adopt(orphans, own, byId);
      });

  /// After the record [info] was written.
  Future<void> recordSaved(ModelInfo info) => _hook('recordSaved', () async {
    final byId = await _recordsById();
    var referenced = false;
    for (final manifest in await _own()) {
      final file = manifest.files.where((f) => f.path == info.id).firstOrNull;
      if (file == null) continue;
      if (_holds(file, info)) {
        referenced = true;
        final image = _image(info);
        if (!_jsonEquals(image, file.record)) {
          await _put(
            manifest.copyWith(
              rev: manifest.rev + 1,
              files: [
                for (final f in manifest.files)
                  f.path == info.id ? f.copyWith(record: image) : f,
              ],
            ),
          );
        }
      } else {
        await _detach(manifest, {info.id});
      }
    }
    if (referenced) return;
    // A file of an active model whose manifest let it go (a damaged exact
    // manifest): that manifest takes it back, as a start would.
    final active = [
      for (final spec in activeSpecs())
        if (spec.files.any((f) => f.filename == info.id)) spec,
    ];
    if (active.isNotEmpty) {
      for (final spec in active) {
        await _writeExact(spec, byId, await _own());
      }
      if (_referenced(await _own(), info)) return;
    }
    await _adopt([info], await _own(), byId);
  });

  /// Before the record [id] is deleted: every manifest loses that file
  /// first, so a deletion that dies halfway leaves no manifest naming a
  /// record that is gone (which a later start could rebuild). Unlike the
  /// other hooks it throws when it fails: the caller must not delete then.
  Future<void> recordDeleting(String id) async {
    if (!await _awaitStart('recordDeleting')) return;
    await lane.run('recordDeleting', () async {
      if (_retired) return;
      for (final manifest in await _own()) {
        if (manifest.files.any((f) => f.path == id)) {
          await _detach(manifest, {id});
        }
      }
    });
  }

  /// In strict test mode, fails when reconciliation finds anything, and when
  /// the storage never started.
  Future<void> verify(String operation, {ModelSpec? removing}) async {
    if (!InstallStorageTestMode.strict) return;
    if (!_started) {
      throw StateError(
        'Install storage did not start before "$operation"; nothing it did '
        'was checked',
      );
    }
    final findings = await check(removing: removing);
    if (findings.isNotEmpty) {
      throw StateError(
        'Install storage bookkeeping after "$operation" left $findings',
      );
    }
  }

  /// Waits for a start in flight; false when the storage has not started
  /// (never asked to, or [degraded]) or is [retired]: then the step is
  /// skipped, and the next start reconciles what it would have written.
  Future<bool> _awaitStart(String name) async {
    // Before waiting on a start: a retired storage's start may never end.
    if (_retired) return _retiredSkip(name);
    if (!_started && _startOutcome == null && _starting != null) {
      await _starting;
    }
    if (_retired) return _retiredSkip(name);
    if (_started) return true;
    if (_degraded) {
      edgeAiLog('[InstallStorage] $name skipped: startup failed');
      if (!_skipSaid) {
        _skipSaid = true;
        restoreNotice(
          'install bookkeeping is off for this session (startup failed); '
          'the next start reconciles',
        );
      }
    }
    return false;
  }

  /// The 2.8 record a manifest file keeps the image of; null without one.
  /// [_imageRecord], for its test: the classifier keeps an unreadable
  /// image from reaching it through the store.
  @visibleForTesting
  static ModelInfo? debugImageRecord(ManifestFile file) => _imageRecord(file);

  static ModelInfo? _imageRecord(ManifestFile file) {
    final image = file.record;
    if (image == null) return null;
    try {
      return ModelInfo.fromJson(Map<String, dynamic>.from(image));
    } catch (e) {
      // The classifier read every image back before (4.7): an image that
      // does not parse here is a bug, said in every build and failed on in
      // a strict test; the file then counts as not the spec's.
      if (InstallStorageTestMode.strict) rethrow;
      restoreNotice(
        'install storage: the record image of ${file.path} did not read back '
        '($e); it is taken as not the uninstalled model\'s',
      );
      return null;
    }
  }

  bool _retiredSaid = false;

  /// A hook of a retired storage: skipped, and said once. A record its
  /// registry's repository still writes after the reset (a late
  /// `saveModel` or `deleteModel`) gets no manifest bookkeeping; the next
  /// start's reconciliation repairs it.
  bool _retiredSkip(String name) {
    edgeAiLog('[InstallStorage] $name skipped: the registry was reset');
    if (!_retiredSaid) {
      _retiredSaid = true;
      restoreNotice(
        'install bookkeeping of a reset registry is off; the next start '
        'reconciles what it did not write',
      );
    }
    return false;
  }

  Future<void> _hook(String name, Future<void> Function() step) async {
    try {
      if (!await _awaitStart(name)) return;
      await lane.run(name, () async {
        if (!_retired) await step();
      });
    } catch (e, st) {
      if (InstallStorageTestMode.strict) rethrow;
      // Bookkeeping only: the install or removal itself has completed, and
      // the next start reconciles what this step did not write.
      _notice(name, e, st);
    }
  }

  static void _notice(String step, Object error, StackTrace stackTrace) {
    edgeAiLog('[InstallStorage] $step failed: $error\n$stackTrace');
    restoreNotice('install bookkeeping ($step) failed: $error\n$stackTrace');
  }

  /// Says [finding] in every build when it removed or brought back
  /// something.
  static void _announce(ReconcileFinding finding) {
    if (finding.kind.isDestructive) {
      restoreNotice('install storage: ${finding.kind.name} ${finding.subject}');
    }
  }

  Future<Map<String, ModelInfo>> _recordsById() async => {
    for (final record in await _records.listInstalled()) record.id: record,
  };

  Future<List<InstallationManifest>> _own() async => [
    for (final stored in await manifests.readAll())
      if (stored case OwnManifest(:final manifest)) manifest,
  ];

  Future<void> _put(InstallationManifest manifest) => manifests.put(manifest);

  static bool _referenced(List<InstallationManifest> own, ModelInfo record) =>
      own.any(
        (m) => m.files.any((f) => f.path == record.id && _holds(f, record)),
      );

  /// Drops [paths] from [manifest]: a required one damages it; one with
  /// nothing left deletes it.
  Future<void> _detach(InstallationManifest manifest, Set<String> paths) async {
    final kept = manifest.files.where((f) => !paths.contains(f.path)).toList();
    if (kept.isEmpty) {
      await manifests.delete(manifest.installationId);
      return;
    }
    final lostRequired = manifest.files.any(
      (f) => paths.contains(f.path) && f.required,
    );
    await _put(
      manifest.copyWith(
        rev: manifest.rev + 1,
        files: kept,
        state: lostRequired && manifest.state != InstallationState.removing
            ? InstallationState.damaged
            : manifest.state,
      ),
    );
  }

  Future<void> _dropMissing(Map<String, ModelInfo> byId) async {
    for (final manifest in await _own()) {
      final missing = {
        for (final f in manifest.files)
          if (!byId.containsKey(f.path)) f.path,
      };
      if (missing.isNotEmpty) await _detach(manifest, missing);
    }
  }

  /// Writes the exact manifest of [spec] and deletes the adopted manifests
  /// (holders aside, damaged ones included) whose files it covers with the
  /// same sources.
  Future<List<ReconcileFinding>> _writeExact(
    ModelSpec spec,
    Map<String, ModelInfo> byId,
    List<InstallationManifest> ownBefore, {
    bool apply = true,
  }) async {
    final findings = <ReconcileFinding>[];
    // Another writer rewrote a file of [spec] from another source: the
    // bytes are that writer's, and [spec] is left with none (4.5).
    if (!builder.recordsAreOf(spec, byId)) return findings;
    final own = ownBefore.isEmpty ? await _own() : ownBefore;
    final id = builder.exactId(spec, byId);
    final existing = own.where((m) => m.installationId == id).firstOrNull;
    final exact = builder.exact(spec, byId, rev: (existing?.rev ?? 0) + 1);
    if (exact == null) return findings;
    // The display name and the install time are not the installation: a
    // spec rebuilt at restore or by another call may name the same files
    // otherwise.
    Map<String, Object?> essence(InstallationManifest m) => {
      ...m.toJson(),
      'rev': 0,
      'displayName': '',
      'installedAt': '',
    };
    final unchanged =
        existing != null &&
        existing.state == InstallationState.installed &&
        _jsonEquals(essence(existing), essence(exact));
    if (!unchanged) {
      findings.add(
        ReconcileFinding(
          ReconcileFindingKind.activeAdopted,
          exact.installationId,
        ),
      );
      if (apply) await _put(exact);
    }
    for (final manifest in own) {
      if (!manifest.adopted ||
          manifest.state == InstallationState.removing ||
          manifest.installationId == exact.installationId) {
        continue;
      }
      final covered = manifest.files.every(
        (f) => exact.files.any(
          (e) => e.path == f.path && _jsonEquals(e.source, f.source),
        ),
      );
      if (covered) {
        final finding = ReconcileFinding(
          ReconcileFindingKind.legacySuperseded,
          manifest.installationId,
        );
        findings.add(finding);
        if (apply) {
          await manifests.delete(manifest.installationId);
          _announce(finding);
        }
      }
    }
    return findings;
  }

  /// Writes adopted manifests for [newRecords], merging a directory member
  /// into its directory's adopted manifest, damaged or not: one directory
  /// never gets two owners.
  Future<List<ReconcileFinding>> _adopt(
    List<ModelInfo> newRecords,
    List<InstallationManifest> own,
    Map<String, ModelInfo> byId, {
    bool apply = true,
  }) async {
    final findings = <ReconcileFinding>[];
    final singles = <ModelInfo>[];
    final directories = <String, List<ModelInfo>>{};
    for (final record in newRecords) {
      final slash = record.id.indexOf('/');
      if (slash < 0) {
        singles.add(record);
      } else {
        (directories[record.id.substring(0, slash)] ??= []).add(record);
      }
    }
    // A directory an exact manifest owns (damaged or not) keeps that one
    // owner: its members come back as single adopted records.
    for (final dir in [...directories.keys]) {
      if (own.any(
        (m) =>
            !m.adopted &&
            m.ownsDirectory == dir &&
            m.state != InstallationState.removing,
      )) {
        singles.addAll(directories.remove(dir)!);
      }
    }
    for (final record in singles) {
      findings.add(
        ReconcileFinding(ReconcileFindingKind.recordAdopted, record.id),
      );
      if (apply) await _put(builder.legacyOf([record]));
    }
    for (final MapEntry(key: dir, value: members) in directories.entries) {
      final groups = own
          .where(
            (m) =>
                m.adopted &&
                m.ownsDirectory == dir &&
                m.state != InstallationState.removing,
          )
          .toList();
      final all = {
        for (final group in groups)
          for (final f in group.files) f.path: ?byId[f.path],
        for (final record in members) record.id: record,
      };
      for (final record in members) {
        findings.add(
          ReconcileFinding(ReconcileFindingKind.recordAdopted, record.id),
        );
      }
      if (!apply) continue;
      final merged = builder.legacyOf(all.values.toList(), directory: dir);
      // The old owners go first: a failure in between leaves members no
      // manifest names, which the next start adopts as one group, never two
      // manifests owning one directory.
      for (final group in groups) {
        if (group.installationId != merged.installationId) {
          await manifests.delete(group.installationId);
        }
      }
      await _put(merged);
    }
    return findings;
  }

  /// Runs one item of an applying pass: a failure is a finding, the pass
  /// goes on, and [_reconcile] reports it incomplete (no marker).
  Future<bool> _item(
    String subject,
    List<ReconcileFinding> findings,
    Future<void> Function() work,
  ) async {
    try {
      await work();
      return true;
    } catch (e, st) {
      if (InstallStorageTestMode.strict) rethrow;
      findings.add(ReconcileFinding(ReconcileFindingKind.itemFailed, subject));
      _notice('reconcile $subject', e, st);
      return false;
    }
  }

  /// Whether the lost record of [file] may be rebuilt from its image
  /// (design 10.3 as changed in PR 1): only core's own file in the legacy
  /// root (never `app:`, `bundle:` or a web location; never on Windows),
  /// probed present (not unknown), at the image's size.
  Future<bool> _mayRebuild(ManifestFile file) async {
    final image = file.record;
    if (image == null ||
        !rebuildLegacyRecords ||
        !file.artifact.startsWith('legacy:') ||
        await _records.isUnknownRecord(file.path)) {
      return false;
    }
    final probe = await bytes.probe(file.artifact);
    return probe.presence == ArtifactPresence.present &&
        probe.sizeBytes == image['sizeBytes'];
  }

  /// Design 10.3, limited to what 2.9.0's first PR owns: fingerprint checks,
  /// state derivation, detaching failed references, rebuilding a lost record
  /// from its image, exact manifests for active models, adopted manifests
  /// for records no manifest names. When [migrating], also the legacy
  /// holders of 10.1. `complete` is false when an item failed.
  Future<({List<ReconcileFinding> findings, bool complete})> _reconcile({
    required bool apply,
    required bool migrating,
    ModelSpec? removing,
  }) async {
    final findings = <ReconcileFinding>[];
    var complete = true;
    Future<void> item(String subject, Future<void> Function() work) async {
      if (!apply) {
        await work();
        return;
      }
      // A start still running when its registry was reset writes no more:
      // the rest is the next start's (no marker either).
      if (_retired) {
        complete = false;
        return;
      }
      complete &= await _item(subject, findings, work);
    }

    void found(ReconcileFinding finding) {
      findings.add(finding);
      if (apply) _announce(finding);
    }

    final stored = await manifests.readAll();
    for (final entry in stored) {
      if (entry is CorruptManifest) {
        await item(entry.installationId, () async {
          found(
            ReconcileFinding(
              ReconcileFindingKind.corruptManifest,
              entry.installationId,
            ),
          );
          if (apply) await manifests.deleteCorrupt(entry);
        });
      }
    }
    final byId = await _recordsById();
    var own = [
      for (final entry in stored)
        if (entry case OwnManifest(:final manifest)) manifest,
    ];

    // Fingerprints.
    for (final manifest in own) {
      if (manifest.state == InstallationState.removing) continue;
      await item(manifest.installationId, () async {
        final kept = <ManifestFile>[];
        var changed = false;
        var lostRequired = false;
        for (final file in manifest.files) {
          final record = byId[file.path];
          if (record != null) {
            if (_holds(file, record)) {
              final image = _image(record);
              if (!_jsonEquals(image, file.record)) {
                found(
                  ReconcileFinding(ReconcileFindingKind.recordDrift, file.path),
                );
                changed = true;
                kept.add(file.copyWith(record: image));
              } else {
                kept.add(file);
              }
            } else {
              found(
                ReconcileFinding(
                  ReconcileFindingKind.fingerprintFailed,
                  file.path,
                ),
              );
              changed = true;
              lostRequired |= file.required;
            }
            continue;
          }
          if (await _mayRebuild(file)) {
            found(
              ReconcileFinding(ReconcileFindingKind.recordRebuilt, file.path),
            );
            if (apply) {
              final rebuilt = ModelInfo.fromJson(
                jsonDecode(jsonEncode(file.record)) as Map<String, dynamic>,
              );
              await _records.saveModel(rebuilt);
              byId[file.path] = rebuilt;
            }
            kept.add(file);
          } else {
            found(
              ReconcileFinding(ReconcileFindingKind.referenceFailed, file.path),
            );
            changed = true;
            lostRequired |= file.required;
          }
        }
        if (!changed) return;
        if (kept.isEmpty) {
          found(
            ReconcileFinding(
              ReconcileFindingKind.manifestDeleted,
              manifest.installationId,
            ),
          );
          if (apply) await manifests.delete(manifest.installationId);
          return;
        }
        if (lostRequired) {
          found(
            ReconcileFinding(
              ReconcileFindingKind.manifestDamaged,
              manifest.installationId,
            ),
          );
        }
        if (apply) {
          await _put(
            manifest.copyWith(
              rev: manifest.rev + 1,
              files: kept,
              state: lostRequired ? InstallationState.damaged : manifest.state,
            ),
          );
        }
      });
    }
    if (apply) own = await _own();

    // Active models without their exact manifest.
    final removedId = removing == null ? null : builder.exactId(removing, byId);
    for (final spec in activeSpecs()) {
      if (removing != null &&
          spec.type == removing.type &&
          builder.exactId(spec, byId) == removedId) {
        continue;
      }
      await item(spec.name, () async {
        final adopted = await _writeExact(spec, byId, own, apply: apply);
        findings.addAll(adopted);
        if (apply && adopted.isNotEmpty) own = await _own();
      });
    }

    // Records no manifest names.
    final orphans = [
      for (final record in byId.values)
        if (!_referenced(own, record)) record,
    ];
    // One item per record and per directory: one that cannot be written
    // does not keep the others, or the marker, from their turn.
    final groups = <String, List<ModelInfo>>{};
    for (final record in orphans) {
      final slash = record.id.indexOf('/');
      final group = slash < 0 ? record.id : '${record.id.substring(0, slash)}/';
      (groups[group] ??= []).add(record);
    }
    for (final MapEntry(key: subject, value: members) in groups.entries) {
      await item('adoption of $subject', () async {
        findings.addAll(await _adopt(members, own, byId, apply: apply));
        if (apply) own = await _own();
      });
    }

    if (migrating) {
      await item('holders', () async {
        findings.addAll(await _addHolders(own, byId, apply: apply));
      });
    }
    return (findings: findings, complete: complete);
  }

  /// Q4: each companion (tokenizer, LoRA) of an exact manifest gets a
  /// `legacy` holder when adopted manifests of the same role exist, which
  /// may have used it before 2.9.0. Retirement is PR 2's.
  Future<List<ReconcileFinding>> _addHolders(
    List<InstallationManifest> own,
    Map<String, ModelInfo> byId, {
    required bool apply,
  }) async {
    final findings = <ReconcileFinding>[];
    final ids = {for (final m in own) m.installationId};
    for (final exact in own) {
      if (exact.state != InstallationState.installed || exact.adopted) {
        continue;
      }
      final siblings = [
        for (final m in own)
          if (m.role == exact.role && m.adopted) m.installationId,
      ]..sort();
      if (siblings.isEmpty) continue;
      for (final file in exact.files) {
        if (file.role != 'tokenizer' && file.role != 'lora') continue;
        final record = byId[file.path];
        if (record == null) continue;
        final holder = builder.legacyOf([record], holderFor: siblings);
        if (!ids.add(holder.installationId)) continue;
        findings.add(
          ReconcileFinding(
            ReconcileFindingKind.holderAdded,
            holder.installationId,
          ),
        );
        if (apply) await _put(holder);
      }
    }
    return findings;
  }

  /// Whether [file]'s fingerprint holds against [record] (4.5): the same
  /// source and size.
  static bool _holds(ManifestFile file, ModelInfo record) =>
      record.sizeBytes == file.sizeBytes &&
      _jsonEquals(ManifestBuilder.sourceJson(record), file.source);

  static Map<String, Object?> _image(ModelInfo record) =>
      jsonDecode(jsonEncode(record.toJson())) as Map<String, Object?>;

  static bool _jsonEquals(Object? a, Object? b) =>
      canonicalJson(a) == canonicalJson(b);
}

/// A future's result or error, carried as a value.
final class _Outcome<T> {
  const _Outcome({this.value, this.error, this.stackTrace});
  final T? value;
  final Object? error;
  final StackTrace? stackTrace;

  T unwrap() {
    if (error case final error?) Error.throwWithStackTrace(error, stackTrace!);
    return value as T;
  }
}
