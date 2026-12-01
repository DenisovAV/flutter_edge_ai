/// Install storage v2, as far as 2.9.0's first PR takes it: the manifests of
/// the four old roles, kept by migration, reconciliation and the bookkeeping
/// after every mutation, all in the lifecycle lane (design 7.0, 8, 10).
///
/// The four old roles still install into the legacy storage root with a 2.8
/// flat record. Each installation also gets a manifest in the adopted form:
/// `legacy:` artifacts (or `app:`, `bundle:`, web locations) and the image of
/// each 2.8 record. Nothing reads the manifests for a decision yet; installs,
/// removals and activations behave as in 2.8.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show kDebugMode;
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
  /// normal operation the bookkeeping must leave nothing to repair. A
  /// bookkeeping write that fails is rethrown instead of reported.
  static bool strict = false;
}

/// One thing reconciliation found to repair.
final class ReconcileFinding {
  const ReconcileFinding(this.kind, this.subject);

  /// What it found: `corruptManifest`, `recordDrift`, `fingerprintFailed`,
  /// `recordRebuilt`, `referenceFailed`, `manifestDeleted`,
  /// `manifestDamaged`, `legacySuperseded`, `recordAdopted`,
  /// `activeAdopted`, `holderAdded`.
  final String kind;

  /// The installation id or record id it concerns.
  final String subject;

  @override
  String toString() => '$kind($subject)';
}

/// See the library documentation.
final class InstallStorage {
  InstallStorage({
    required this.store,
    required this.records,
    required ArtifactLocator locator,
    required this.bytes,
    this.v2Root,
    String? macHome,
    LifecycleLane? lane,
  }) : manifests = InstallStateManifestStore(store),
       builder = ManifestBuilder(locator: locator, macHome: macHome),
       lane = lane ?? LifecycleLane.instance;

  final InstallStateStore store;
  final InstallationManifestStore manifests;

  /// The 2.8 records, read and rebuilt without the bookkeeping hooks.
  final ModelRepository records;
  final ArtifactBytes bytes;
  final V2Root? v2Root;
  final ManifestBuilder builder;
  final LifecycleLane lane;

  /// The specs of the active models, which get exact manifests. Set by the
  /// model manager.
  List<ModelSpec> Function() activeSpecs = _none;
  static List<ModelSpec> _none() => const [];

  bool _started = false;

  /// Whether [startUp] has run: the hooks wait for it, since startup
  /// reconciles whatever they would have written.
  bool get started => _started;

  /// Opens the store and the v2 root, migrates a store without a marker,
  /// then reconciles (design 5.3, 10.1, 10.3). Returns what reconciliation
  /// repaired.
  Future<List<ReconcileFinding>> startUp() => lane.run('startUp', () async {
    await store.open();
    // Nothing is written into the v2 root before PR M and PR 8b, so a root
    // that cannot be opened (before the first unlock; or an app's host
    // widget test, where path_provider and core's channel have no native
    // side) is said here and fails its first use instead of initialize.
    try {
      await v2Root?.open();
    } on V2RootException catch (e, st) {
      if (InstallStorageTestMode.strict) rethrow;
      _notice('v2 root', e, st);
    }
    try {
      final marker = await manifests.readMarker();
      final findings = await _reconcile(apply: true, migrating: marker == null);
      if (marker == null) {
        // Last: a kill before it runs the migration again at the next
        // start, which converges on the same manifests.
        await manifests.writeMarker(const StoreMarker(schema: manifestSchema));
      }
      _started = true;
      if (findings.isNotEmpty) {
        edgeAiLog('[InstallStorage] startup reconciled: $findings');
      }
      return findings;
    } catch (e, st) {
      if (InstallStorageTestMode.strict) rethrow;
      // The manifests are bookkeeping in this release: the session goes on
      // without them, and the next start migrates and reconciles again.
      _notice('startup', e, st);
      return const <ReconcileFinding>[];
    }
  });

  /// Reconciliation in check mode: what it would repair, changing nothing.
  /// [removing]: a spec whose uninstall is under way; it may still be
  /// active until the caller clears its identity, and needs no manifest.
  Future<List<ReconcileFinding>> check({ModelSpec? removing}) => lane.run(
    'check',
    () => _reconcile(apply: false, migrating: false, removing: removing),
  );

  /// After [spec] became the active model of its role: its exact manifest,
  /// in state `installed`, replacing the `legacy` manifests of the same
  /// files.
  Future<void> recordActivated(ModelSpec spec) =>
      _hook('recordActivated', () async {
        final byId = await _recordsById();
        await _writeExact(spec, byId, const []);
      });

  /// After [spec] was uninstalled: the manifests of its identity go, every
  /// manifest loses the files whose records went, and a file of [spec] kept
  /// for another model keeps a manifest.
  Future<void> recordRemoved(ModelSpec spec) =>
      _hook('recordRemoved', () async {
        final identity = ManifestBuilder.identityOf(spec);
        for (final manifest in await _own()) {
          if (manifest.role == spec.type.name &&
              manifest.identity != null &&
              _jsonEquals(manifest.identity, identity)) {
            await manifests.delete(manifest.installationId);
          }
        }
        final byId = await _recordsById();
        await _dropMissing(byId);
        final own = await _own();
        final orphans = [
          for (final file in spec.files)
            if (byId[file.filename] case final record?
                when !own.any(
                  (m) => m.files.any(
                    (f) => f.path == record.id && _holds(f, record),
                  ),
                ))
              record,
        ];
        if (orphans.isNotEmpty) await _adopt(orphans, own, byId);
      });

  /// After the record [info] was written.
  Future<void> recordSaved(ModelInfo info) => _hook('recordSaved', () async {
    final byId = await _recordsById();
    final own = await _own();
    var referenced = false;
    for (final manifest in own) {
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
    if (!referenced) await _adopt([info], await _own(), byId);
  });

  /// After the record [id] was deleted: every manifest loses that file.
  Future<void> recordDeleted(String id) => _hook('recordDeleted', () async {
    for (final manifest in await _own()) {
      if (manifest.files.any((f) => f.path == id)) {
        await _detach(manifest, {id});
      }
    }
  });

  /// In strict test mode, fails when reconciliation finds anything.
  Future<void> verify(String operation, {ModelSpec? removing}) async {
    if (!InstallStorageTestMode.strict || !_started) return;
    final findings = await check(removing: removing);
    if (findings.isNotEmpty) {
      throw StateError(
        'Install storage bookkeeping after "$operation" left $findings',
      );
    }
  }

  Future<void> _hook(String name, Future<void> Function() step) async {
    if (!_started) return;
    try {
      await lane.run(name, step);
    } catch (e, st) {
      if (InstallStorageTestMode.strict) rethrow;
      // Bookkeeping only: the install or removal itself has completed, and
      // the next start reconciles what this step did not write.
      _notice(name, e, st);
    }
  }

  static void _notice(String step, Object error, StackTrace stackTrace) {
    edgeAiLog('[InstallStorage] $step failed: $error\n$stackTrace');
    if (!kDebugMode) {
      // ignore: avoid_print
      print('[flutter_edge_ai] install bookkeeping ($step) failed: $error');
    }
  }

  Future<Map<String, ModelInfo>> _recordsById() async => {
    for (final record in await records.listInstalled()) record.id: record,
  };

  Future<List<InstallationManifest>> _own() async => [
    for (final stored in await manifests.readAll())
      if (stored case OwnManifest(:final manifest)) manifest,
  ];

  Future<void> _put(InstallationManifest manifest) async {
    await manifests.put(manifest);
  }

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

  /// Writes the exact manifest of [spec] and deletes the `legacy` manifests
  /// (holders aside) whose files it covers with the same sources. Returns the
  /// findings, for reconciliation.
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
    final existing = own
        .where((m) => m.installationId == builder.exactId(spec, byId))
        .firstOrNull;
    final exact = builder.exact(spec, byId, rev: (existing?.rev ?? 0) + 1);
    if (exact == null) return findings;
    final unchanged =
        existing != null &&
        existing.state == InstallationState.installed &&
        _jsonEquals(
          {...existing.toJson(), 'rev': 0},
          {...exact.toJson(), 'rev': 0},
        );
    if (!unchanged) {
      findings.add(ReconcileFinding('activeAdopted', exact.installationId));
      if (apply) await _put(exact);
    }
    for (final manifest in own) {
      if (manifest.state != InstallationState.legacy ||
          manifest.legacyHolderFor != null ||
          manifest.installationId == exact.installationId) {
        continue;
      }
      final covered = manifest.files.every(
        (f) => exact.files.any(
          (e) => e.path == f.path && _jsonEquals(e.source, f.source),
        ),
      );
      if (covered) {
        findings.add(
          ReconcileFinding('legacySuperseded', manifest.installationId),
        );
        if (apply) await manifests.delete(manifest.installationId);
      }
    }
    return findings;
  }

  /// Writes `legacy` manifests for [newRecords], merging a directory member
  /// into its directory's manifest.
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
    for (final record in singles) {
      findings.add(ReconcileFinding('recordAdopted', record.id));
      if (apply) await _put(builder.legacyOf([record]));
    }
    for (final MapEntry(key: dir, value: members) in directories.entries) {
      final group = own
          .where(
            (m) =>
                m.state == InstallationState.legacy &&
                m.ownsDirectory == dir &&
                m.legacyHolderFor == null,
          )
          .firstOrNull;
      final all = {
        for (final f in group?.files ?? const <ManifestFile>[])
          f.path: ?byId[f.path],
        for (final record in members) record.id: record,
      };
      for (final record in members) {
        findings.add(ReconcileFinding('recordAdopted', record.id));
      }
      if (!apply) continue;
      if (group != null) await manifests.delete(group.installationId);
      await _put(builder.legacyOf(all.values.toList(), directory: dir));
    }
    return findings;
  }

  /// Design 10.3, limited to what 2.9.0's first PR owns: fingerprint checks,
  /// state derivation, detaching failed references, rebuilding a lost record
  /// from its image, exact manifests for active models, `legacy` manifests
  /// for records no manifest names. When [migrating] (no store marker yet),
  /// also the legacy holders of 10.1.
  Future<List<ReconcileFinding>> _reconcile({
    required bool apply,
    required bool migrating,
    ModelSpec? removing,
  }) async {
    final findings = <ReconcileFinding>[];
    final stored = await manifests.readAll();
    for (final entry in stored) {
      if (entry is CorruptManifest) {
        findings.add(ReconcileFinding('corruptManifest', entry.installationId));
        if (apply) await manifests.deleteCorrupt(entry);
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
      final kept = <ManifestFile>[];
      var changed = false;
      var lostRequired = false;
      for (final file in manifest.files) {
        final record = byId[file.path];
        if (record != null) {
          if (_holds(file, record)) {
            final image = _image(record);
            if (!_jsonEquals(image, file.record)) {
              findings.add(ReconcileFinding('recordDrift', file.path));
              changed = true;
              kept.add(file.copyWith(record: image));
            } else {
              kept.add(file);
            }
          } else {
            findings.add(ReconcileFinding('fingerprintFailed', file.path));
            changed = true;
            lostRequired |= file.required;
          }
          continue;
        }
        final presence = await bytes.probe(file.artifact);
        final image = file.record;
        if (presence != ArtifactPresence.absent &&
            image != null &&
            !await records.isUnknownRecord(file.path)) {
          findings.add(ReconcileFinding('recordRebuilt', file.path));
          if (apply) {
            final rebuilt = ModelInfo.fromJson(
              jsonDecode(jsonEncode(image)) as Map<String, dynamic>,
            );
            await records.saveModel(rebuilt);
            byId[file.path] = rebuilt;
          }
          kept.add(file);
        } else {
          findings.add(ReconcileFinding('referenceFailed', file.path));
          changed = true;
          lostRequired |= file.required;
        }
      }
      if (!changed) continue;
      if (kept.isEmpty) {
        findings.add(
          ReconcileFinding('manifestDeleted', manifest.installationId),
        );
        if (apply) await manifests.delete(manifest.installationId);
      } else {
        if (lostRequired) {
          findings.add(
            ReconcileFinding('manifestDamaged', manifest.installationId),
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
      }
    }
    if (apply) own = await _own();

    // Active models without their exact manifest.
    final removed = removing == null
        ? null
        : (removing.type.name, ManifestBuilder.identityOf(removing));
    for (final spec in activeSpecs()) {
      if (removed != null &&
          spec.type.name == removed.$1 &&
          _jsonEquals(ManifestBuilder.identityOf(spec), removed.$2)) {
        continue;
      }
      final found = await _writeExact(spec, byId, own, apply: apply);
      findings.addAll(found);
      if (apply && found.isNotEmpty) own = await _own();
    }

    // Records no manifest names.
    final referenced = {
      for (final manifest in own)
        for (final file in manifest.files)
          if (byId[file.path] case final record? when _holds(file, record))
            file.path,
    };
    final orphans = [
      for (final record in byId.values)
        if (!referenced.contains(record.id)) record,
    ];
    if (orphans.isNotEmpty) {
      findings.addAll(await _adopt(orphans, own, byId, apply: apply));
      if (apply) own = await _own();
    }

    if (migrating) {
      findings.addAll(await _addHolders(own, byId, apply: apply));
    }
    return findings;
  }

  /// Q4: each companion (tokenizer, LoRA) of an exact manifest gets a
  /// `legacy` holder when `legacy` manifests of the same role exist, which
  /// may have used it before 2.9.0. Retirement is PR 2's.
  Future<List<ReconcileFinding>> _addHolders(
    List<InstallationManifest> own,
    Map<String, ModelInfo> byId, {
    required bool apply,
  }) async {
    final findings = <ReconcileFinding>[];
    final ids = {for (final m in own) m.installationId};
    for (final exact in own) {
      if (exact.state != InstallationState.installed) continue;
      final siblings = [
        for (final m in own)
          if (m.role == exact.role &&
              m.state == InstallationState.legacy &&
              m.legacyHolderFor == null)
            m.installationId,
      ]..sort();
      if (siblings.isEmpty) continue;
      for (final file in exact.files) {
        if (file.role != 'tokenizer' && file.role != 'lora') continue;
        final record = byId[file.path];
        if (record == null) continue;
        final holder = builder.legacyOf([record], holderFor: siblings);
        if (!ids.add(holder.installationId)) continue;
        findings.add(ReconcileFinding('holderAdded', holder.installationId));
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
