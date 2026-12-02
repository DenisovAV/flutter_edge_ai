part of '../../mobile/flutter_edge_ai_mobile.dart';

/// Main unified model manager that orchestrates all model operations
class MobileModelManager extends ModelFileManager
    implements InstalledModelActivation, ActiveEmbeddingIdentityObserver {
  MobileModelManager({
    ActiveEmbeddingIdentityPersistence? activeEmbeddingIdentityPersistence,
  }) : _activeEmbeddingIdentityCoordinator =
           ActiveEmbeddingIdentityCoordinator.shared(
             activeEmbeddingIdentityPersistence ??
                 (ServiceRegistry.isInitialized
                     ? ServiceRegistry
                           .instance
                           .activeEmbeddingIdentityPersistence
                     : const SharedPreferencesActiveEmbeddingIdentityPersistence()),
           ) {
    _activeEmbeddingIdentityCoordinator.registerObserver(this);
  }

  final ActiveEmbeddingIdentityCoordinator _activeEmbeddingIdentityCoordinator;

  /// Single-flight init guard. Cached so concurrent callers share one
  /// initialization. Init only restores the previously-active model identity
  /// (#227); a restore failure degrades to "no active model" rather than
  /// throwing, so a corrupt/unreadable prefs state never blocks app startup
  /// (#314 follow-up). The cached future therefore always completes normally.
  Future<void>? _initFuture;

  /// Initializes the unified model manager. Idempotent and concurrency-safe.
  Future<void> initialize() => _initFuture ??= _doInit();

  @override
  Future<void> ensureInitialized() => initialize();

  Future<void> _doInit() async {
    // Copies an earlier install replaced and could not delete yet; before any
    // restore, so none of them is in use. Never throws.
    await releasePendingCopies();
    // Restoring the previously-active models is best-effort, one kind at a
    // time: a failure in one (e.g. unreadable SharedPreferences, a record
    // core cannot read back) must not abort app startup, nor cost the other
    // kinds their active model; the user can re-install/select that one.
    // (#314 follow-up) The stack trace keeps a restore bug diagnosable.
    for (final (kind, restore) in [
      ('inference', _restoreActiveInferenceModel),
      ('embedding', _restoreActiveEmbeddingModel),
      ('stt', _restoreActiveSttModel),
      ('tts', _restoreActiveTtsModel),
    ]) {
      try {
        await restore();
      } catch (e, st) {
        // A strict test sees the restore's failure itself (a companion
        // record that could not be deleted, item 37), not this notice.
        if (InstallStorage.strictTestMode) rethrow;
        // Said in release builds too; the stack trace is for debug builds.
        restoreNotice(
          'the active $kind model was not restored, starting without one: $e',
        );
        edgeAiLog('UnifiedModelManager: $kind restore failed at\n$st');
      }
    }
    await _startInstallStorage();
    edgeAiLog('UnifiedModelManager initialized');
    // Reclaim multi-GB download temp files orphaned by failed / cancelled /
    // process-killed downloads (#383). Fire-and-forget: it must never block or
    // fail app startup, and it self-delays past WorkManager rescheduling before
    // reading the "no active downloads" gate.
    unawaited(_reclaimOrphanedDownloadTemps());
  }

  /// Deletes orphaned `background_downloader` partial temp files left in the
  /// Android persistent internal dir (`filesDir`) by downloads that failed,
  /// were cancelled, or died with the process (#383).
  ///
  /// background_downloader streams a large-file download into a randomly-named
  /// temp `filesDir/com.bbflight.background_downloader<rand>` and only moves it
  /// to the model path on success. On a resumable failure it deliberately KEEPS
  /// the partial; a fresh retry or a process-kill/WorkManager-restart then
  /// allocates a NEW temp and orphans the old one — filesDir is never reclaimed
  /// by the OS, so multi-GB partials accumulate forever.
  ///
  /// This runs only when it is SAFE: a live/queued download's temp path is not
  /// visible from Dart, so the sweep bails if any task is active, skips temps
  /// touched recently (a just-(re)started download), and preserves temps a
  /// valid pending resume would reuse.
  Future<void> _reclaimOrphanedDownloadTemps() async {
    // Temp-file lifecycle + `filesDir` location are Android-specific; on iOS the
    // resume data is opaque (not a temp path) and the leak doesn't apply.
    if (!Platform.isAndroid) return;
    try {
      // Let WorkManager finish re-registering any process-killed download so
      // the active-tasks gate below reflects reality (avoids racing — and then
      // deleting — a just-restarted download's temp on cold start).
      await Future<void>.delayed(const Duration(seconds: 5));
      final downloader = FileDownloader();
      await downloader.resumeFromBackground();

      // Narrow the blanket gate to GENUINELY-RUNNING native tasks. A legacy
      // record re-materialized by resumeFromBackground() shows up as a *paused*
      // task; gating on "any active task" would let one stale paused record wedge
      // reclaim forever — exactly the R2 upgrade-mid-download scenario (#383).
      // ignore: invalid_use_of_visible_for_testing_member
      final storage = downloader.database.storage;
      final pausedIds = (await storage.retrieveAllPausedTasks())
          .map((t) => t.taskId)
          .toSet();
      final allIds = (await downloader.allTasks(
        allGroups: true,
      )).map((t) => t.taskId).toSet();
      final nativeRunningIds = allIds.difference(pausedIds);

      // Reconcile every group-scoped resume record against the current scheme,
      // BEFORE the blanket sweep. Purge legacy records (temp + resume/paused/db
      // state); keep current-scheme and still-running temps.
      final resumeData = await storage.retrieveAllResumeData();
      final keep = <String>{};
      for (final r in resumeData) {
        if (r.task.group != SmartDownloader.downloadGroup) continue;
        try {
          final expectedId = computeTaskId(
            r.task.baseDirectory,
            r.task.directory,
            r.task.filename,
          );
          Duration tempAge;
          try {
            tempAge = DateTime.now().difference(
              await File(r.tempFilepath).lastModified(),
            );
          } catch (_) {
            tempAge =
                kDownloadTempMinReclaimAge; // treat unknown mtime as eligible-old
          }
          final decision = reconcileResumeRecord(
            taskId: r.task.taskId,
            expectedId: expectedId,
            isNativeRunning: nativeRunningIds.contains(r.task.taskId),
            tempAge: tempAge,
          );
          switch (decision) {
            case ReclaimDecision.keep:
              keep.add(r.tempFilepath);
            case ReclaimDecision.skip:
              break;
            case ReclaimDecision.purge:
              try {
                await File(r.tempFilepath).delete();
              } catch (_) {}
              await storage.removeResumeData(r.task.taskId);
              await storage.removePausedTask(r.task.taskId);
              await downloader.database.deleteRecordWithId(r.task.taskId);
              edgeAiLog(
                'Reclaimed legacy download record ${r.task.taskId} (#383)',
              );
          }
        } catch (e) {
          edgeAiLog('Reclaim: skipped record ${r.task.taskId} ($e) (#383)');
          continue;
        }
      }

      // Blanket filesystem sweep only when nothing is actively writing a temp.
      if (nativeRunningIds.isNotEmpty) {
        edgeAiLog(
          'Download-temp sweep skipped: ${nativeRunningIds.length} running task(s) (#383)',
        );
        return;
      }
      final dir = await getApplicationSupportDirectory();
      final reclaimed = await sweepOrphanedDownloadTemps(dir, keepPaths: keep);
      edgeAiLog(
        'Download-temp reclaim: kept ${keep.length}, reclaimed $reclaimed (#383)',
      );
    } catch (e, st) {
      edgeAiLog('Orphaned download-temp reclaim failed (non-fatal): $e\n$st');
    }
  }

  /// Rehydrate `_activeInferenceModel` from the identity that
  /// the installer persisted on the previous run (#227).
  ///
  /// Without this, `isModelInstalled()` returns true after restart
  /// (because the file exists) but `getActiveModel()` throws —
  /// callers had to re-invoke `installModel()` every launch.
  Future<void> _restoreActiveInferenceModel() async {
    final identity = await _activeIdentities.read(ActiveIdentityKind.inference);
    final modelTypeName = identity?[PreferencesKeys.activeInferenceModelType];
    final fileTypeName = identity?[PreferencesKeys.activeInferenceFileType];
    final filename = identity?[PreferencesKeys.activeInferenceFilename];

    if (modelTypeName == null || fileTypeName == null || filename == null) {
      return;
    }

    final ModelType modelType;
    final ModelFileType fileType;
    try {
      modelType = ModelType.values.byName(modelTypeName);
      fileType = ModelFileType.values.byName(fileTypeName);
    } catch (e) {
      restoreNotice(
        '[ModelManager] active model restore: unknown enum value ($modelTypeName / $fileTypeName) — skipping',
      );
      return;
    }

    if (fileType == ModelFileType.builtIn) {
      // Built-in OS models have no file at getReadTargetPath. Reconstruct the
      // inert bundled-source carrier persisted at install time.
      _activeInferenceModel = InferenceModelSpec(
        name: filename,
        modelSource: BundledSource(filename),
        modelType: modelType,
        fileType: fileType,
      );
      edgeAiLog('[ModelManager] restored active built-in model: $filename');
      return;
    }

    // DIRECTORY model (ORT-GenAI): the persisted primary filename is the
    // subpath `<modelId>/genai_config.json`. Rebuild the whole bundle from the
    // repository records under that subdir — the repository is the single
    // source of truth `_isModelInstalled` also checks, so restore and
    // install-check cannot desync. Reconstructing via `FileSource(path)` (the
    // single-file path below) would re-derive a BARE leaf filename, missing the
    // subpath repo key, and `isModelInstalled` would be false every launch.
    if (fileType == ModelFileType.onnx && filename.contains('/')) {
      await _restoreActiveInferenceDirectory(filename, modelType, fileType);
      return;
    }

    final filePath = await _installedFileLocation(filename);
    if (filePath == null) {
      restoreNotice(
        '[ModelManager] active model restore: $filename is not installed or '
        'missing — skipping',
      );
      return;
    }

    // The LoRA is part of what was activated: a model restored without it
    // loads with no adapter and no error. When its file is gone there is
    // nothing to restore, as when the model's own file is.
    final loraFilename = identity?[PreferencesKeys.activeInferenceLoraFilename];
    String? loraPath;
    if (loraFilename != null) {
      loraPath = await _installedFileLocation(loraFilename);
      if (loraPath == null) {
        restoreNotice(
          '[ModelManager] active model restore: the LoRA of $filename '
          '($loraFilename) is not installed or missing — skipping',
        );
        return;
      }
    }

    _activeInferenceModel = InferenceModelSpec(
      name: filename,
      modelSource: FileSource(filePath),
      loraSource: loraPath == null ? null : FileSource(loraPath),
      modelType: modelType,
      fileType: fileType,
      // Null when the file's own name is the recorded one — core keeps its
      // copies under their install names, so for them it always is —, else
      // the recorded name, which InferenceModelSpec checks again.
      filename: renamedFrom(FileSource(filePath), filename),
    );
    edgeAiLog('[ModelManager] restored active inference model: $filename');
  }

  /// Where the installed [filename] is, from its own repository record — never
  /// from an active identity, which can name another model's source — or null
  /// when it is not installed or not there.
  ///
  /// Where the engine opens it when the model is activated
  /// ([restoredFileLocation]): a file the app installed with `fromFile` in
  /// place, where it was recorded (on iOS, in the app's current container); a
  /// bundled resource in the iOS bundle, or core's copy of it on Android under
  /// its resource name; every other file is core's, in core's directory.
  /// Nothing else is tried: a file with the same name somewhere else is not
  /// this one. A file that is there but cannot be
  /// read still counts, so the engine's open reports why instead of the model
  /// quietly not being active — as long as it can be seen at all: one in a
  /// directory the app may no longer list reads as not there.
  Future<String?> _installedFileLocation(String filename) async {
    final record = await ServiceRegistry.instance.modelRepository.loadModel(
      filename,
    );
    if (record == null) return null;
    final location = await restoredFileLocation(record);
    return location != null &&
            await ServiceRegistry.instance.fileSystemService.fileExists(
              location,
            )
        ? location
        : null;
  }

  /// Restores a DIRECTORY (ORT-GenAI) active model from the repository records
  /// under `<modelId>/`. [primaryFilename] is the persisted subpath
  /// `<modelId>/<primaryBareLeaf>` (the file the engine loads from). Every
  /// member is rebuilt with an EXPLICIT subpath filename (never derived from a
  /// source), primary first, so `getModelFilePaths.values.first` resolves inside
  /// the model directory.
  Future<void> _restoreActiveInferenceDirectory(
    String primaryFilename,
    ModelType modelType,
    ModelFileType fileType,
  ) async {
    final slash = primaryFilename.indexOf('/');
    final modelId = primaryFilename.substring(0, slash);
    final primaryBare = primaryFilename.substring(slash + 1);

    final repository = ServiceRegistry.instance.modelRepository;
    final members = (await repository.listInstalled())
        .where((m) => m.id.startsWith('$modelId/'))
        .toList();
    if (!members.any((m) => m.id == primaryFilename)) {
      restoreNotice(
        '[ModelManager] active directory model restore: no primary record '
        '"$primaryFilename" — skipping',
      );
      return;
    }

    // Every member must be physically present, or the model cannot load.
    for (final m in members) {
      final p = await ModelFileSystemManager.getModelFilePath(m.id);
      if (!File(p).existsSync()) {
        restoreNotice(
          '[ModelManager] active directory model restore: missing file $p '
          '— skipping',
        );
        return;
      }
    }

    DirectoryBundleFile toMember(repo.ModelInfo m) =>
        DirectoryBundleFile.member(
          modelId: modelId,
          bareName: m.id.substring(modelId.length + 1),
          primaryName: primaryBare,
          source: m.source,
        );
    final bundle = <DirectoryBundleFile>[
      ...members.where((m) => m.id == primaryFilename).map(toMember),
      ...members.where((m) => m.id != primaryFilename).map(toMember),
    ];

    _activeInferenceModel = InferenceModelSpec(
      name: modelId,
      modelSource: bundle.first.source,
      modelType: modelType,
      fileType: fileType,
      directoryFiles: bundle,
    );
    edgeAiLog(
      '[ModelManager] restored active directory model: $modelId '
      '(${bundle.length} files)',
    );
  }

  /// A plain tokenizer record a companion migration could not delete (item
  /// 35), still there once the embedder has an identity record of the
  /// namespaced name: deleted on the record path too, under the migration's
  /// own condition (the same source). A failure is said, as there.
  /// Plain companion names [_dropLeftoverPlainCompanion] has said it kept,
  /// in this isolate.
  @visibleForTesting
  static final Set<String> keptPlainCompanionsSaid = {};

  Future<void> _dropLeftoverPlainCompanion(
    String modelFilename,
    String tokenizerFilename,
  ) async {
    final prefix = '${FileNameUtils.getBaseName(modelFilename)}__';
    if (!tokenizerFilename.startsWith(prefix)) return;
    final plain = tokenizerFilename.substring(prefix.length);
    if (plain.isEmpty) return;
    final repository = ServiceRegistry.instance.modelRepository;
    if (await repository.isUnknownRecord(plain)) return;
    final original = await repository.loadModel(plain);
    final current = await repository.loadModel(tokenizerFilename);
    if (original == null ||
        current == null ||
        original.source.encode() != current.source.encode()) {
      return;
    }
    // Where core keeps each record's copy. None for the plain one (the app's
    // own file, an iOS bundle resource), or the same for both (an Android
    // bundled copy is named after its resource): nothing could have moved.
    // Otherwise only once the migration really moved it: a file at the
    // namespaced copy and none at the plain one. If not, the records say a
    // move the files do not show; the plain record then stays, and is said.
    final from = await coreCopyLocation(original);
    final to = await coreCopyLocation(current);
    if (from != null && from != to) {
      final moved =
          to != null && File(to).existsSync() && !File(from).existsSync();
      if (!moved) {
        // Once per isolate per name: every restore of the session would
        // say it again. A new start says it again (no state is kept).
        if (keptPlainCompanionsSaid.add(plain)) {
          final what = File(from).existsSync()
              ? 'a file is still at "$from" (a legacy copy the namespaced '
                    'record does not read)'
              : 'no file is at "$to", the namespaced record\'s copy';
          restoreNotice(
            '[ModelManager] the plain companion record "$plain" was kept: '
            '$what. To drop it, delete "$from" or uninstall "$plain" '
            '(FlutterEdgeAi.uninstallModel)',
          );
        }
        return;
      }
    }
    await ModelFileSystemManager.forgetExternalFile(plain);
    await _deleteMigratedCompanion(repository, plain);
  }

  /// Deletes the plain record a companion migration replaced; false when
  /// that fails. The restore goes on, as in 2.8, and says so; the caller then
  /// leaves the persisted name plain, so the next start migrates again and
  /// deletes it.
  Future<bool> _deleteMigratedCompanion(
    repo.ModelRepository repository,
    String persistedFilename,
  ) async {
    try {
      await repository.deleteModel(persistedFilename);
      return true;
    } catch (e) {
      // A strict test sees the failure itself, not the notice.
      if (InstallStorage.strictTestMode) rethrow;
      restoreNotice(
        '[ModelManager] the migrated companion record "$persistedFilename" '
        'was not deleted ($e); the next start tries again',
      );
      return false;
    }
  }

  /// One-time migration of a pre-refactor (plain-named) COMPANION file to its
  /// namespaced install identity, run from the active-model restore paths.
  ///
  /// The break this fixes: `EmbeddingModelSpec.files` / `SttModelSpec.files`
  /// now ALWAYS derive the namespaced tokenizer name (`<modelId>__<basename>`),
  /// but a model installed BEFORE the install-identity-namespacing refactor
  /// (2026-08-02) persisted + repository-keyed the PLAIN basename. So after
  /// upgrade `_isModelInstalled` (which checks the repo under the namespaced
  /// key) returns false for a model that is physically present, and
  /// `createEmbeddingModel()` / `createSttModel()` throw on first launch.
  ///
  /// This is the ONE place [FileSystemService.adoptLegacyFile] is safe to call
  /// for a colliding-basename companion (its docstring forbids blind calls):
  /// RESTORE operates on a single KNOWN active model, so [modelId]
  /// unambiguously identifies which model the plain file belongs to — the
  /// pre-refactor collision meant only the last-installed (= the active) model's
  /// tokenizer could exist on disk under the plain name.
  ///
  /// The repository records say what to do:
  /// - one under the namespaced name already — left by an earlier launch that
  ///   stopped before the persisted name was rewritten, or by a newer install
  ///   of this model: it is the current one and is never overwritten from the
  ///   plain one. A plain record with the same source is that earlier
  ///   launch's leftover and goes; one with another source belongs to an
  ///   older install and stays;
  /// - none under the plain name: nothing to migrate;
  /// - a `fromFile` file: the app's, used in place — only the record and its
  ///   registration move to the namespaced name, the file is never renamed;
  /// - anything else: core's copy, renamed to the namespaced name, keeping
  ///   where it came from.
  ///
  /// Then rewrites the persisted active filename ([prefsKey]) so the next
  /// launch restores the namespaced identity directly. A plain name that is
  /// left as it is (nothing recorded, no file to rename) stays persisted; the
  /// restore then finds it not installed.
  Future<({String name, bool retry})> _migrateLegacyCompanionForRestore({
    required String modelId,
    required String persistedFilename,
    required repo.ModelType repoType,
    required String prefsKey,
  }) async {
    final namespaced = FileNameUtils.namespaced(modelId, persistedFilename);
    // Already namespaced (post-refactor install) — nothing to migrate.
    if (namespaced == persistedFilename) {
      return (name: persistedFilename, retry: false);
    }

    final repository = ServiceRegistry.instance.modelRepository;
    // A newer version of the app holds either name: adopt nothing, rename
    // nothing, write no record over it.
    if (await repository.isUnknownRecord(persistedFilename) ||
        await repository.isUnknownRecord(namespaced)) {
      return (name: persistedFilename, retry: false);
    }
    final prefs = await SharedPreferences.getInstance();
    final original = await repository.loadModel(persistedFilename);
    final current = await repository.loadModel(namespaced);
    if (current != null) {
      if (original != null &&
          original.source.encode() == current.source.encode()) {
        await ModelFileSystemManager.forgetExternalFile(persistedFilename);
        if (!await _deleteMigratedCompanion(repository, persistedFilename)) {
          return (name: namespaced, retry: true);
        }
      }
      await prefs.setString(prefsKey, namespaced);
      return (name: namespaced, retry: false);
    }
    if (original == null) return (name: persistedFilename, retry: false);

    final source = original.source;
    if (source is FileSource) {
      final registry = ServiceRegistry.instance.protectedFilesRegistry;
      await registry.protect(namespaced);
      await registry.registerExternalPath(namespaced, source.path);
    } else {
      final fs = ServiceRegistry.instance.fileSystemService;
      final adopted = await fs.adoptLegacyFile(persistedFilename, namespaced);
      if (!adopted &&
          !File(await fs.getWriteTargetPath(namespaced)).existsSync()) {
        // No namespaced file and no plain file to adopt — leave the plain
        // identity untouched; the restore reports it missing.
        return (name: persistedFilename, retry: false);
      }
    }
    await repository.saveModel(
      repo.ModelInfo(
        id: namespaced,
        source: source,
        installedAt: original.installedAt,
        sizeBytes: original.sizeBytes,
        type: repoType,
        hasLoraWeights: false,
      ),
    );
    await ModelFileSystemManager.forgetExternalFile(persistedFilename);
    // A plain record that could not be deleted keeps the persisted name
    // plain, so the next start deletes it; this restore already reads the
    // namespaced record, whose file the plain one no longer names.
    if (!await _deleteMigratedCompanion(repository, persistedFilename)) {
      return (name: namespaced, retry: true);
    }
    await prefs.setString(prefsKey, namespaced);
    edgeAiLog(
      '[ModelManager] migrated legacy companion "$persistedFilename" -> '
      '"$namespaced" (install-identity-namespacing)',
    );
    return (name: namespaced, retry: false);
  }

  /// Mirror of [_restoreActiveInferenceModel] for the embedding pair
  /// (model + tokenizer).
  Future<void> _restoreActiveEmbeddingModel() async {
    final lease = await _activeEmbeddingIdentityCoordinator.readLease();
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    final encodedRecord = lease.encodedRecord;
    if (encodedRecord != null) {
      final decoded = ActiveEmbeddingIdentityRecord.decode(encodedRecord);
      final record = decoded.record;
      if (record != null) {
        if (!record.active) return;
        // Each file is found through its own repository record, as for
        // inference and STT. An uninstall keeps a `fromFile` file, so the file
        // being there does not mean the embedder still is; its records do.
        // A record with no tokenizer file (schema v2, a container; schema v3,
        // a file its backend reads without one) has no tokenizer file to find.
        final modelPath = await _installedFileLocation(record.modelFilename!);
        if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
        String? tokenizerPath;
        if (!record.isSelfContained) {
          tokenizerPath = await _installedFileLocation(
            record.tokenizerFilename!,
          );
          if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) {
            return;
          }
        }
        if (modelPath == null ||
            (!record.isSelfContained && tokenizerPath == null)) {
          restoreNotice(
            '[ModelManager] active embedding record: '
            '${record.isSelfContained ? record.modelFilename : '${record.modelFilename} or ${record.tokenizerFilename}'} '
            'is not installed or missing — skipping',
          );
          return;
        }
        if (!record.isSelfContained) {
          await _dropLeftoverPlainCompanion(
            record.modelFilename!,
            record.tokenizerFilename!,
          );
          if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) {
            return;
          }
        }
        final restoredSpec = record.toSpec(
          runtimeModelSource: FileSource(modelPath),
          runtimeTokenizerSource: tokenizerPath == null
              ? null
              : FileSource(tokenizerPath),
        );
        if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
        _publishCommittedEmbeddingSpec(restoredSpec, lease.generation);
        edgeAiLog(
          '[ModelManager] restored active embedding record: '
          '${record.modelFilename}',
        );
        return;
      }
      edgeAiLog(
        '[ModelManager] active embedding record malformed or unsupported — '
        'failing closed',
      );
      reportRejectedActiveEmbeddingIdentity(
        decoded.rejection ?? 'it could not be decoded',
      );
      return;
    }

    await _restoreLegacyActiveEmbeddingModel(lease);
  }

  Future<void> _restoreLegacyActiveEmbeddingModel(
    ActiveEmbeddingIdentityReadLease lease,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    final modelFilename = prefs.getString(
      PreferencesKeys.activeEmbeddingFilename,
    );
    final tokenizerFilename = prefs.getString(
      PreferencesKeys.activeEmbeddingTokenizerFilename,
    );

    if (modelFilename == null || tokenizerFilename == null) {
      return;
    }

    final modelFilenameExplicit =
        prefs.getBool(PreferencesKeys.activeEmbeddingModelFilenameExplicit) ??
        false;
    final tokenizerFilenameExplicit =
        prefs.getBool(
          PreferencesKeys.activeEmbeddingTokenizerFilenameExplicit,
        ) ??
        false;
    // Only source-derived tokenizer identities are eligible for the one-time
    // pre-namespacing migration. An explicitly persisted artifact identity is
    // already authoritative and must never be rewritten from its basename.
    var effectiveTokenizerFilename = tokenizerFilename;
    // The plain record could not be deleted: the restore reads the
    // namespaced one, and writes no identity record over the plain keys, so
    // the next start migrates again and deletes it.
    var migrationPending = false;
    if (!tokenizerFilenameExplicit) {
      final migrated = await _migrateLegacyCompanionForRestore(
        modelId: FileNameUtils.getBaseName(modelFilename),
        persistedFilename: tokenizerFilename,
        repoType: repo.ModelType.embedding,
        prefsKey: PreferencesKeys.activeEmbeddingTokenizerFilename,
      );
      effectiveTokenizerFilename = migrated.name;
      migrationPending = migrated.retry;
      if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    }
    final modelPath = await _installedFileLocation(modelFilename);
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    final tokenizerPath = await _installedFileLocation(
      effectiveTokenizerFilename,
    );
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    if (modelPath == null || tokenizerPath == null) {
      restoreNotice(
        '[ModelManager] active embedding restore: $modelFilename or '
        '$effectiveTokenizerFilename is not installed or missing — skipping',
      );
      return;
    }

    // The 2.3 spec rules can refuse what 2.2 wrote under these keys (a
    // .litertlm paired with a tokenizer). Fail closed and say why, as the
    // record path does — never let it escape and skip the restores after it.
    final EmbeddingModelSpec runtimeSpec;
    final EmbeddingModelSpec identitySpec;
    try {
      runtimeSpec = EmbeddingModelSpec(
        name: modelFilename,
        modelSource: FileSource(modelPath),
        tokenizerSource: FileSource(tokenizerPath),
        modelFilename: modelFilenameExplicit ? modelFilename : null,
        tokenizerFilename: tokenizerFilenameExplicit
            ? effectiveTokenizerFilename
            : null,
      );
      final originalModelSource = ModelSource.tryDecode(
        prefs.getString(PreferencesKeys.activeEmbeddingSource) ?? '',
      );
      final originalTokenizerSource = ModelSource.tryDecode(
        prefs.getString(PreferencesKeys.activeEmbeddingTokenizerSource) ?? '',
      );
      identitySpec = EmbeddingModelSpec(
        name: modelFilename,
        modelSource: originalModelSource ?? runtimeSpec.modelSource,
        tokenizerSource: originalTokenizerSource ?? runtimeSpec.tokenizerSource,
        modelFilename: modelFilenameExplicit ? modelFilename : null,
        tokenizerFilename: tokenizerFilenameExplicit
            ? effectiveTokenizerFilename
            : null,
      );
    } on ArgumentError catch (e) {
      reportRejectedActiveEmbeddingIdentity(
        'its pre-2.3 identity keys name a model the 2.3 rules refuse: '
        '${e.message}',
      );
      return;
    }
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    if (migrationPending) {
      _publishCommittedEmbeddingSpec(runtimeSpec, lease.generation);
      edgeAiLog(
        '[ModelManager] restored active embedding model: $modelFilename '
        '(its identity record is written once the migration completes)',
      );
      return;
    }
    final mutation = _activeEmbeddingIdentityCoordinator.enqueueOrThrow(
      ActiveEmbeddingIdentityRecord.fromSpec(identitySpec),
    );
    final committed = await mutation.committed;
    if (committed) {
      _publishCommittedEmbeddingSpec(runtimeSpec, mutation.generation);
    }
    edgeAiLog('[ModelManager] restored active embedding model: $modelFilename');
  }

  /// Mirror of [_restoreActiveEmbeddingModel] for the STT pair
  /// (model + tokenizer). The model is SELECTABLE, so [SttModelType] is also
  /// persisted/restored (unlike embeddings, which have no type dimension).
  Future<void> _restoreActiveSttModel() async {
    final identity = await _activeIdentities.read(ActiveIdentityKind.stt);
    final modelFilename = identity?[PreferencesKeys.activeSttFilename];
    final tokenizerFilename =
        identity?[PreferencesKeys.activeSttTokenizerFilename];
    final sttModelTypeName = identity?[PreferencesKeys.activeSttModelType];

    if (modelFilename == null ||
        tokenizerFilename == null ||
        sttModelTypeName == null) {
      return;
    }
    // Keys written one by one by an older release can come from two models.
    if (!ActiveIdentityStore.sttModelMatchesSource(
      modelFilename,
      identity?[PreferencesKeys.activeSttSource],
    )) {
      restoreNotice(
        '[ModelManager] active STT restore: the stored source is not '
        '$modelFilename — skipping',
      );
      return;
    }

    final SttModelType sttModelType;
    try {
      sttModelType = SttModelType.values.byName(sttModelTypeName);
    } catch (e) {
      restoreNotice(
        '[ModelManager] active STT restore: unknown SttModelType ($sttModelTypeName) — skipping',
      );
      return;
    }

    // The model weight keeps its plain basename (only companions are
    // namespaced), so only the tokenizer can carry a pre-namespacing name.
    final modelId = FileNameUtils.getBaseName(modelFilename);
    await _migrateLegacyCompanionForRestore(
      modelId: modelId,
      persistedFilename: tokenizerFilename,
      repoType: repo.ModelType.stt,
      prefsKey: PreferencesKeys.activeSttTokenizerFilename,
    );
    final namespaced = FileNameUtils.namespaced(modelId, tokenizerFilename);
    final tokenizerName =
        await ServiceRegistry.instance.modelRepository.isInstalled(namespaced)
        ? namespaced
        : tokenizerFilename;
    final modelPath = await _installedFileLocation(modelFilename);
    final tokenizerPath = await _installedFileLocation(tokenizerName);
    if (modelPath == null || tokenizerPath == null) {
      restoreNotice(
        '[ModelManager] active STT restore: $modelFilename or $tokenizerName '
        'is not installed or missing — skipping',
      );
      return;
    }

    _activeSttModel = SttModelSpec(
      name: modelFilename,
      modelSource: FileSource(modelPath),
      tokenizerSource: FileSource(tokenizerPath),
      sttModelType: sttModelType,
    );
    edgeAiLog('[ModelManager] restored active STT model: $modelFilename');
  }

  /// Mirror of [_restoreActiveSttModel] for TTS. The bundle files are
  /// re-derived from [TtsModelType.manifest]; each is resolved to its local
  /// path (namespaced by [FileNameUtils.namespaced] — TTS restore does not
  /// persist per-file filenames the way Inference/Embedding/STT do, since
  /// _persistActiveTtsIdentity only stores `name` + `ttsModelType`, so the
  /// namespaced on-disk filename must be re-derived here, matching exactly
  /// what TtsBundleFile.fromSource computes at install time) and required
  /// to exist. Where the file lives comes from its repository record: a file
  /// used in place (`fromFile`, or `fromBundled` on iOS) is found where it
  /// was installed from, the rest in the managed directory.
  Future<void> _restoreActiveTtsModel() async {
    final identity = await _activeIdentities.read(ActiveIdentityKind.tts);
    final name = identity?[PreferencesKeys.activeTtsName];
    final typeName = identity?[PreferencesKeys.activeTtsModelType];
    if (name == null || typeName == null) return;

    final TtsModelType ttsModelType;
    try {
      ttsModelType = TtsModelType.values.byName(typeName);
    } catch (e) {
      restoreNotice(
        '[ModelManager] active TTS restore: unknown TtsModelType ($typeName) — skipping',
      );
      return;
    }

    final fs = ServiceRegistry.instance.fileSystemService;
    final repository = ServiceRegistry.instance.modelRepository;
    final paths = <String, String>{};
    for (final fn in ttsModelType.manifest) {
      final namespacedFn = FileNameUtils.namespaced(ttsModelType.name, fn);
      final String? p;
      try {
        // No record, not installed — whatever is left at its path.
        p = switch ((await repository.loadModel(namespacedFn))?.source) {
          null => null,
          FileSource(:final path) => await appFileLocationNow(path),
          BundledSource(:final resourceName) => await fs.getBundledResourcePath(
            resourceName,
          ),
          _ => await fs.getReadTargetPath(namespacedFn),
        };
      } catch (e) {
        restoreNotice(
          '[ModelManager] active TTS restore: cannot resolve $namespacedFn ($e) — skipping',
        );
        return;
      }
      if (p == null) {
        restoreNotice(
          '[ModelManager] active TTS restore: $namespacedFn is not installed — skipping',
        );
        return;
      }
      if (!File(p).existsSync()) {
        restoreNotice(
          '[ModelManager] active TTS restore: file missing ($namespacedFn) — skipping',
        );
        return;
      }
      paths[fn] = p;
    }

    _activeTtsModel = TtsModelSpec.fromManifest(
      name: name,
      ttsModelType: ttsModelType,
      sourceFor: (fn) => FileSource(paths[fn]!),
    );
    edgeAiLog('[ModelManager] restored active TTS model: $name');
  }

  /// Internal method for ModelSpec-based operations. Returns what releases
  /// the copies the install replaced; run it once [spec] is active.
  Future<CopyRelease> _ensureModelReadySpec(ModelSpec spec) async {
    await _ensureInitialized();

    edgeAiLog('UnifiedModelManager: Ensuring model ready - ${spec.name}');

    try {
      final release = await _ensureModelReady(spec);
      edgeAiLog('UnifiedModelManager: Model ${spec.name} is ready');
      return release;
    } catch (e) {
      edgeAiLog(
        'UnifiedModelManager: Failed to ensure model ready - ${spec.name}: $e',
      );
      rethrow;
    }
  }

  /// Installs [spec]'s files by the rule every installer follows (see
  /// install_rule.dart), applying the replace policy first when anything is
  /// to be installed.
  Future<CopyRelease> _ensureModelReady(ModelSpec spec) async {
    edgeAiLog('🔍 Ensuring model ready: ${spec.name}');
    var steps = await planInstall(spec.files);
    if (spec.replacePolicy == ModelReplacePolicy.replace &&
        steps.any((step) => step.installs)) {
      await _handleModelSwitching(spec);
      // The switch uninstalled every other model of the type.
      steps = await planInstall(spec.files);
    }
    try {
      return await installPlanned(steps, modelType: _toRepoType(spec.type));
    } on ModelStorageException {
      rethrow;
    } catch (e) {
      throw ModelStorageException(
        'Failed to install ${spec.name}',
        e,
        '_ensureModelReady',
      );
    }
  }

  /// Handles model switching according to replace policy
  Future<void> _handleModelSwitching(ModelSpec spec) async {
    // If replace policy, clean up every OTHER model of this type before
    // installing this one: its own files stay, installed or about to be.
    if (spec.replacePolicy == ModelReplacePolicy.replace) {
      edgeAiLog(
        'Policy-based replacement: cleaning up other ${spec.type.name} models',
      );
      final own = {for (final file in spec.files) file.filename};

      // Clean up tasks first: their files are deleted through the records,
      // which keep a file the app installed with `fromFile`.
      await _cleanupAllTasksOfType(spec.type, keep: own);

      // Delete all installed models of this type from ModelRepository
      final installedFiles = await getInstalledModels(spec.type);
      final registry = ServiceRegistry.instance;
      final repository = registry.modelRepository;

      for (final filename in installedFiles) {
        if (own.contains(filename)) continue;
        try {
          await _uninstallFile(filename, repository);
        } catch (e) {
          edgeAiLog('Failed to delete model file $filename: $e');
        }
      }
    }
  }

  /// Clean up all tasks and files of a specific type, but those named in
  /// [keep].
  Future<void> _cleanupAllTasksOfType(
    ModelManagementType type, {
    Set<String> keep = const {},
  }) async {
    try {
      edgeAiLog('Cleaning up all tasks of type: ${type.name}');

      final downloader = FileDownloader();
      final records = await downloader.database.allRecords();
      int cleanedCount = 0;

      for (final record in records) {
        final filename = record.task.filename;
        final modelType = _detectModelType(filename);

        if (modelType == type && !keep.contains(filename)) {
          cleanedCount++;
          try {
            await ModelFileSystemManager.deleteModelFile(filename);
          } catch (e) {
            edgeAiLog('Could not delete partial file $filename: $e');
          }
        }
      }

      if (cleanedCount > 0) {
        edgeAiLog('Cleaned up $cleanedCount tasks of type ${type.name}');
      }

      // Cancel only THIS type's tasks (deletes their paused temps) before the
      // group reset; cancelling the whole group here would abort an unrelated
      // model type's in-flight download (#383/#5).
      try {
        final groupTasks = await downloader.allTasks(
          group: SmartDownloader.downloadGroup,
          includeTasksWaitingToRetry: true,
        );
        final ofType = groupTasks
            .where((t) => _detectModelType(t.filename) == type)
            .map((t) => t.taskId)
            .toList();
        if (ofType.isNotEmpty) {
          await downloader.cancelTasksWithIds(ofType);
        }
      } catch (e) {
        edgeAiLog('Failed to cancel ${type.name} tasks before reset: $e');
      }

      // Reset background_downloader tasks
      try {
        await downloader.reset(group: SmartDownloader.downloadGroup);
      } catch (e) {
        edgeAiLog('Failed to reset background_downloader tasks: $e');
      }
    } catch (e) {
      edgeAiLog('Failed to cleanup tasks of type ${type.name}: $e');
    }
  }

  /// Detect model type from filename
  ModelManagementType _detectModelType(String filename) {
    final extension = filename.split('.').last.toLowerCase();

    switch (extension) {
      case 'tflite':
      case 'json':
        return ModelManagementType.embedding;
      case 'bin':
      case 'task':
      case 'gguf':
        return ModelManagementType.inference;
      default:
        return ModelManagementType.inference;
    }
  }

  /// Modern API: Ensures a model spec is ready for use
  @override
  Future<void> ensureModelReadyFromSpec(ModelSpec spec) async {
    if (spec is InferenceModelSpec && spec.fileType == ModelFileType.builtIn) {
      await _ensureInitialized();
      await _activateModel(spec);
      return;
    }
    final release = await _ensureModelReadySpec(spec);

    // Set as active model (automatically routes by type)
    await _activateModel(spec);
    await release.run(this, spec);
  }

  /// Downloads a model with progress tracking
  @override
  Stream<DownloadProgress> downloadModelWithProgress(
    ModelSpec spec, {
    String? token,
  }) async* {
    await _ensureInitialized();

    edgeAiLog(
      'UnifiedModelManager: Starting download with progress - ${spec.name}',
    );

    try {
      yield* _downloadModelWithProgress(spec, token: token);
      edgeAiLog('UnifiedModelManager: Download completed - ${spec.name}');

      // Set as active model after successful download (same as Modern API)
      await _activateModel(spec);
    } catch (e) {
      edgeAiLog('UnifiedModelManager: Download failed - ${spec.name}: $e');
      rethrow;
    }
  }

  /// Internal implementation of download with progress
  Stream<DownloadProgress> _downloadModelWithProgress(
    ModelSpec spec, {
    String? token,
  }) async* {
    // Before any byte, and outside the try: its catch deletes the spec's
    // files, and a file a newer version of the app installed must stay.
    await refuseForeignRecords(spec.files);
    try {
      final totalFiles = spec.files.length;

      for (int i = 0; i < spec.files.length; i++) {
        final file = spec.files[i];
        final filePath = await ModelFileSystemManager.getModelFilePath(
          file.filename,
        );

        // Emit progress for current file start
        yield DownloadProgress(
          currentFileIndex: i,
          totalFiles: totalFiles,
          currentFileProgress: 0,
          currentFileName: file.filename,
        );

        // Download current file via ServiceRegistry handlers
        await for (final progress in _downloadSingleFileWithProgress(
          source: file.source,
          targetPath: filePath,
          token: token,
          modelType: _toRepoType(spec.type),
        )) {
          yield DownloadProgress(
            currentFileIndex: i,
            totalFiles: totalFiles,
            currentFileProgress: progress,
            currentFileName: file.filename,
          );
        }

        // Validate downloaded file
        final minSize = ModelFileSystemManager.getMinimumSize(file.extension);
        if (!await ModelFileSystemManager.isFileValid(
          filePath,
          minSizeBytes: minSize,
        )) {
          throw ModelValidationException(
            'Downloaded file failed validation: ${file.filename}',
            null,
            filePath,
          );
        }
      }

      // Note: Handlers already saved each file to ModelRepository

      // Emit final progress
      yield DownloadProgress(
        currentFileIndex: totalFiles,
        totalFiles: totalFiles,
        currentFileProgress: 100,
        currentFileName: 'Complete',
      );
    } catch (e) {
      // Cleanup any partial files
      await ModelFileSystemManager.cleanupFailedDownload(spec);

      if (e is ModelException || e is DownloadException) {
        rethrow;
      } else {
        throw ModelDownloadException(
          'Failed to download model: ${spec.name}',
          e,
        );
      }
    }
  }

  /// Downloads a single file with progress tracking via ServiceRegistry
  Stream<int> _downloadSingleFileWithProgress({
    required ModelSource source,
    required String targetPath,
    String? token,
    repo.ModelType modelType = repo.ModelType.inference,
  }) async* {
    // Delegate to ServiceRegistry handler
    if (source is! NetworkSource) {
      throw ModelStorageException(
        'Cannot download from ${source.runtimeType}, only NetworkSource supported',
        null,
        '_downloadSingleFileWithProgress',
      );
    }

    // Create new NetworkSource with token if provided
    final networkSource = token != null
        ? NetworkSource(source.url, authToken: token)
        : source;

    final registry = ServiceRegistry.instance;
    final handler = registry.networkHandler;

    // Use handler's progress stream
    await for (final progress in handler.installWithProgress(
      networkSource,
      modelType: modelType,
    )) {
      yield progress;
    }
  }

  /// Downloads a model without progress tracking
  @override
  Future<void> downloadModel(ModelSpec spec, {String? token}) async {
    await _ensureInitialized();

    edgeAiLog('UnifiedModelManager: Starting download - ${spec.name}');

    try {
      await for (final _ in _downloadModelWithProgress(spec, token: token)) {
        // Just consume the stream without emitting progress
      }
      edgeAiLog('UnifiedModelManager: Download completed - ${spec.name}');

      // Set as active model after successful download (same as Modern API)
      await _activateModel(spec);
    } catch (e) {
      edgeAiLog('UnifiedModelManager: Download failed - ${spec.name}: $e');
      rethrow;
    }
  }

  /// Checks if a model is installed and valid
  @override
  Future<bool> isModelInstalled(ModelSpec spec) async {
    await _ensureInitialized();

    try {
      final result = await _isModelInstalled(spec);
      edgeAiLog('UnifiedModelManager: Model ${spec.name} installed: $result');
      return result;
    } catch (e) {
      edgeAiLog(
        'UnifiedModelManager: Failed to check if model installed - ${spec.name}: $e',
      );
      return false;
    }
  }

  /// Internal implementation of model installation check
  Future<bool> _isModelInstalled(ModelSpec spec) async {
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;

    // Check that ALL files from spec are installed in repository
    for (final file in spec.files) {
      if (!await repository.isInstalled(file.filename)) {
        return false;
      }
    }

    // Validate all files exist and are valid on filesystem
    return await ModelFileSystemManager.validateModelFiles(spec);
  }

  /// Uninstalls one file: deletes core's copy — never a file the app
  /// installed with `fromFile` — forgets what such an install registered,
  /// and drops the record last, so a failure leaves a retry its record.
  ///
  /// Without a record the file is already uninstalled and nothing is
  /// deleted: whatever has that name now is not core's to remove, and may be
  /// the app's own file in core's directory.
  Future<void> _uninstallFile(
    String filename,
    repo.ModelRepository repository,
  ) async {
    final record = await repository.loadModel(filename);
    if (record != null && record.source is! FileSource) {
      await ModelFileSystemManager.deleteModelFile(filename);
      // A directory model's member, kept for another active model by that
      // model's directory's uninstall: the last one out removes the
      // directory too.
      if (filename.contains('/')) {
        final parent = File(
          await ModelFileSystemManager.getModelFilePath(filename),
        ).parent;
        if (await parent.exists() && await parent.list().isEmpty) {
          await parent.delete();
        }
      }
    }
    await ModelFileSystemManager.forgetExternalFile(filename);
    if (record != null) await repository.deleteModel(filename);
  }

  /// Deletes a model and all its files. A file the app installed with
  /// `fromFile` is the app's own and stays where it is.
  @override
  Future<void> deleteModel(ModelSpec spec) async {
    await _ensureInitialized();

    edgeAiLog('UnifiedModelManager: Deleting model - ${spec.name}');
    final removalId = await _removalIdOf(spec);

    try {
      final registry = ServiceRegistry.instance;
      final repository = registry.modelRepository;

      // A file another active model reads (an LLM and an embedder installed
      // from one URL share its record) stays, with its record: that model's
      // own uninstall removes it later.
      final read = {
        for (final model in [
          ?activeInferenceModel,
          ?activeEmbeddingModel,
          ?activeSttModel,
          ?activeTtsModel,
        ])
          // Another role's: this role's active model is the one going. A
          // built-in OS model reads no file: its spec's name is a carrier.
          if (model.type != spec.type && !readsNoFile(model))
            for (final file in model.files) file.filename,
      };
      var kept = false;
      for (final file in spec.files) {
        if (read.contains(file.filename)) {
          kept = true;
          continue;
        }
        await _uninstallFile(file.filename, repository);
      }

      // Directory (ORT-GenAI) model: its members lived in a per-model
      // subdirectory. Remove the now-empty subdir so it doesn't accumulate
      // (deleteModelFile only removes the individual files inside it). Not
      // when a member another active model reads was kept: it is in there.
      if (!kept && spec is InferenceModelSpec && spec.directoryFiles != null) {
        final dirName = spec.directoryFiles!.first.filename.split('/').first;
        final dirPath = await ModelFileSystemManager.getModelFilePath(dirName);
        final dir = Directory(dirPath);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }

      await (await _startedInstallStorage())?.recordRemoved(removalId, spec);
      edgeAiLog('UnifiedModelManager: Model deleted - ${spec.name}');
    } catch (e) {
      // A removal that stopped halfway: each record deletion already let
      // its manifests go; the files of [spec] still recorded keep one. The
      // removal's own error is the one reported.
      try {
        await (await _startedInstallStorage())?.recordRemoved(null, spec);
      } catch (bookkeeping) {
        edgeAiLog('[InstallStorage] after a failed delete: $bookkeeping');
      }
      edgeAiLog(
        'UnifiedModelManager: Failed to delete model - ${spec.name}: $e',
      );
      throw ModelStorageException(
        'Failed to delete model: ${spec.name}',
        e,
        'deleteModel',
      );
    }
    // Outside the try: a strict-mode finding is no delete failure.
    await _verifyInstallStorage('deleteModel ${spec.name}', removing: spec);
  }

  repo.ModelType _toRepoType(ModelManagementType type) => switch (type) {
    ModelManagementType.inference => repo.ModelType.inference,
    ModelManagementType.embedding => repo.ModelType.embedding,
    ModelManagementType.stt => repo.ModelType.stt,
    ModelManagementType.tts => repo.ModelType.tts,
  };

  /// Gets all installed models for a specific type
  @override
  Future<List<String>> getInstalledModels(ModelManagementType type) async {
    await _ensureInitialized();

    try {
      final registry = ServiceRegistry.instance;
      final repository = registry.modelRepository;

      final modelType = _toRepoType(type);

      // Get all installed models and filter by type
      final allModels = await repository.listInstalled();
      final files = allModels
          .where((info) => info.type == modelType)
          .map((info) => info.id)
          .toList();

      edgeAiLog(
        'UnifiedModelManager: Found ${files.length} installed files for type $type',
      );
      return files;
    } catch (e) {
      edgeAiLog(
        'UnifiedModelManager: Failed to get installed models for type $type: $e',
      );
      return [];
    }
  }

  /// Checks if ANY model of the given type is installed
  @override
  Future<bool> isAnyModelInstalled(ModelManagementType type) async {
    await _ensureInitialized();

    try {
      final files = await getInstalledModels(type);
      return files.isNotEmpty;
    } catch (e) {
      edgeAiLog(
        'UnifiedModelManager: Failed to check if any model is installed for type $type: $e',
      );
      return false;
    }
  }

  /// Performs cleanup of orphaned files
  @override
  Future<void> performCleanup() async {
    await _ensureInitialized();

    edgeAiLog('UnifiedModelManager: Performing cleanup');

    try {
      // 1. Get protected files from ModelRepository
      final protectedFiles = await _getAllProtectedFiles();

      final downloader = FileDownloader();
      // 2. Cancel every task in the group FIRST — cancellation deletes paused
      //    temp files (reset() only clears records), so this must precede both
      //    reset and the fragment sweep (#383/#5).
      final groupTasks = await downloader.allTasks(
        group: SmartDownloader.downloadGroup,
        includeTasksWaitingToRetry: true,
      );
      await downloader.cancelTasksWithIds(
        groupTasks.map((t) => t.taskId).toList(),
      );
      // 3. Reset residual records.
      await downloader.reset(group: SmartDownloader.downloadGroup);
      // 4. Filesystem cleanup last — now only truly-orphaned fragments remain.
      await ModelFileSystemManager.cleanupOrphanedFiles(
        protectedFiles: protectedFiles,
        enableResumeDetection: true,
      );

      edgeAiLog('UnifiedModelManager: Cleanup completed');
    } catch (e) {
      edgeAiLog('UnifiedModelManager: Cleanup failed: $e');
      rethrow;
    }
  }

  /// Get all protected files from ModelRepository
  ///
  /// Names as the cleanup scans see files on disk: each record's name, and
  /// for a file the app installed with `fromFile` also the name the file has.
  /// An app's tokenizer in its Documents (core's directory on Android and
  /// iOS) keeps its own name while its record has the namespaced one, and
  /// must never be swept as an orphan.
  Future<List<String>> _getAllProtectedFiles() async => [
    ...await _knownProtectedFiles(),
    ...await _foreignProtectedFiles(),
  ];

  /// The files this release's records hold.
  Future<List<String>> _knownProtectedFiles() async => [
    for (final info
        in await ServiceRegistry.instance.modelRepository.listInstalled()) ...[
      info.id,
      if (info.source case FileSource(path: final file)) path.basename(file),
    ],
  ];

  /// The names records of a type this release does not know (a later
  /// release's) hold: listInstalled leaves them out, and their files must
  /// stay too. The scan compares base names; storage stats read the relative
  /// paths.
  Future<List<String>> _foreignProtectedFiles() async => [
    for (final name
        in await ServiceRegistry.instance.modelRepository
            .listUnknownRecordFileNames()) ...[
      if (!path.isAbsolute(name)) name,
      path.basename(name),
    ],
  ];

  /// Validates all files for a model specification
  @override
  Future<bool> validateModel(ModelSpec spec) async {
    await _ensureInitialized();

    try {
      final result = await ModelFileSystemManager.validateModelFiles(spec);
      edgeAiLog('UnifiedModelManager: Model ${spec.name} validation: $result');
      return result;
    } catch (e) {
      edgeAiLog(
        'UnifiedModelManager: Failed to validate model - ${spec.name}: $e',
      );
      return false;
    }
  }

  /// Gets the file paths for an installed model
  @override
  Future<Map<String, String>?> getModelFilePaths(ModelSpec spec) async {
    await _ensureInitialized();

    // Null means "not installed" and nothing else. A lookup that FAILS — the
    // repository or the file system throwing — surfaces its own error: turned
    // into null it read as a missing model, and the caller was told to
    // install something that was installed all along.
    if (!await _isModelInstalled(spec)) {
      return null;
    }

    final filePaths = <String, String>{};

    final registry = ServiceRegistry.instance;
    final fileSystem = registry.fileSystemService;

    for (final file in spec.files) {
      // Get path based on source type
      final String path;
      if (file is DirectoryBundleFile) {
        // Directory (ORT-GenAI) member: its identity is the explicit subpath
        // `<modelId>/<bareLeaf>` under the model storage dir — resolve by
        // filename regardless of the carrier source type (a restored bundle
        // may carry a network/file source, but the on-disk location is always
        // the subdir).
        path = await ModelFileSystemManager.getModelFilePath(file.filename);
      } else if (file.source is FileSource) {
        // External file - use path from source
        path = (file.source as FileSource).path;
      } else if (file.source is BundledSource) {
        // Bundled source - get platform-specific bundled path
        final bundledSource = file.source as BundledSource;
        path = await fileSystem.getBundledResourcePath(
          bundledSource.resourceName,
        );
      } else {
        // Downloaded/Asset file - use standard app directory
        path = await ModelFileSystemManager.getModelFilePath(file.filename);
      }
      filePaths[file.prefsKey] = path;
    }

    return filePaths;
  }

  /// Creates a bundled inference model specification (for production builds)
  ///
  /// Use this for models packaged with your app in native platform assets:
  /// - Android: android/src/main/assets/models/
  /// - iOS: Xcode Bundle Resources
  /// - Web: web/assets/models/
  ///
  /// Example:
  /// ```dart
  /// final spec = MobileModelManager.createBundledInferenceSpec(
  ///   resourceName: 'gemma3-270m-it-q8.task',
  /// );
  /// await manager.ensureModelReadyFromSpec(spec);
  /// ```
  static InferenceModelSpec createBundledInferenceSpec({
    required String resourceName,
    String? loraResourceName,
    ModelReplacePolicy replacePolicy = ModelReplacePolicy.replace,
    ModelType modelType = ModelType.general,
    ModelFileType fileType = ModelFileType.task,
  }) {
    // Extract name from resource (without extension)
    final name = resourceName.split('.').first;

    return InferenceModelSpec(
      name: name,
      modelSource: BundledSource(resourceName),
      loraSource: loraResourceName != null
          ? BundledSource(loraResourceName)
          : null,
      replacePolicy: replacePolicy,
      modelType: modelType,
      fileType: fileType,
    );
  }

  /// Creates a bundled embedding model specification (for production builds)
  ///
  /// Use this for embedding models packaged with your app in native platform assets.
  ///
  /// Example:
  /// ```dart
  /// final spec = MobileModelManager.createBundledEmbeddingSpec(
  ///   modelResourceName: 'embeddinggemma-300M_seq256_mixed-precision.tflite',
  ///   tokenizerResourceName: 'sentencepiece.model',
  /// );
  /// await manager.ensureModelReadyFromSpec(spec);
  /// ```
  static EmbeddingModelSpec createBundledEmbeddingSpec({
    required String modelResourceName,
    required String tokenizerResourceName,
    ModelReplacePolicy replacePolicy = ModelReplacePolicy.keep,
  }) {
    final name = modelResourceName.split('.').first;

    return EmbeddingModelSpec(
      name: name,
      modelSource: BundledSource(modelResourceName),
      tokenizerSource: BundledSource(tokenizerResourceName),
      replacePolicy: replacePolicy,
    );
  }

  /// Ensures the manager is initialized
  Future<void> _ensureInitialized() => initialize();

  /// The registry's, once it exists; managers used before `initialize`
  /// (tests) read and write 2.8's keys directly, as before.
  ActiveIdentityPersistence get _activeIdentities =>
      ServiceRegistry.isInitialized
      ? ServiceRegistry.instance.activeIdentities
      : const SharedPreferencesActiveIdentityPersistence();

  /// Install storage v2's bookkeeping, once the registry exists.
  InstallStorage? get _installStorage => ServiceRegistry.isInitialized
      ? ServiceRegistry.instance.installStorage
      : null;

  /// The active specs whose files have records: those get exact manifests.
  List<ModelSpec> _activeSpecsWithFiles() => [
    for (final spec in <ModelSpec?>[
      activeInferenceModel,
      activeEmbeddingModel,
      activeSttModel,
      activeTtsModel,
    ])
      if (spec != null && !readsNoFile(spec)) spec,
  ];

  /// Migration and reconciliation, after the active models are restored
  /// (design 10.1: exact manifests come from their identities).
  Future<void> _startInstallStorage() async {
    final storage = _installStorage;
    if (storage == null) return;
    storage.activeSpecs = _activeSpecsWithFiles;
    await storage.startUp();
  }

  /// Starts the current registry's install storage as initialization does,
  /// for tests that reset the registry under this process-wide manager.
  @visibleForTesting
  Future<void> ensureInstallStorageStarted() async {
    await _startedInstallStorage();
  }

  /// The install storage of the current registry, started on first use:
  /// a registry made after this manager's initialization (tests reset it)
  /// migrates and reconciles before its first hook.
  ///
  /// Started once per registry: a start that failed leaves the storage
  /// degraded for the session (its hooks say they skip), never retried on
  /// every mutation, and never thrown into the caller's operation.
  Future<InstallStorage?> _startedInstallStorage() async {
    final storage = _installStorage;
    if (storage != null && !storage.startAttempted) {
      await _startInstallStorage();
    }
    return storage;
  }

  /// The exact id of [spec]'s manifest before an uninstall deletes its
  /// records; null when bookkeeping cannot tell (then the removal's record
  /// deletions alone update the manifests).
  Future<String?> _removalIdOf(ModelSpec spec) async {
    try {
      return await (await _startedInstallStorage())?.exactIdOf(spec);
    } catch (e) {
      edgeAiLog('[InstallStorage] id of ${spec.name} not read: $e');
      return null;
    }
  }

  /// After a lifecycle operation: in strict test mode, nothing is left for
  /// reconciliation to repair.
  Future<void> _verifyInstallStorage(
    String operation, {
    ModelSpec? removing,
  }) async =>
      (await _startedInstallStorage())?.verify(operation, removing: removing);

  @override
  Future<void> clearModelCache() async {
    await _ensureInitialized();
    _activeInferenceModel = null;
    _activeEmbeddingModel = null;
    edgeAiLog('Model cache cleared');
  }

  @override
  Future<void> clearActiveInferenceIdentity() async {
    await _ensureInitialized();
    try {
      await _activeIdentities.clear(ActiveIdentityKind.inference);
      _activeInferenceModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveInferenceIdentity failed: $e');
      rethrow;
    }
    await _verifyInstallStorage('clearActiveInferenceIdentity');
    edgeAiLog('Active inference identity cleared');
  }

  @override
  Future<void> clearActiveEmbeddingIdentity() async {
    try {
      final mutation = _activeEmbeddingIdentityCoordinator.enqueueOrThrow(
        const ActiveEmbeddingIdentityRecord.cleared(),
      );
      await mutation.committed;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveEmbeddingIdentity failed: $e');
      rethrow;
    }
    await _verifyInstallStorage('clearActiveEmbeddingIdentity');
    edgeAiLog('Active embedding identity cleared');
  }

  @override
  Future<void> clearActiveSttIdentity() async {
    await _ensureInitialized();
    try {
      await _activeIdentities.clear(ActiveIdentityKind.stt);
      _activeSttModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveSttIdentity failed: $e');
      rethrow;
    }
    await _verifyInstallStorage('clearActiveSttIdentity');
    edgeAiLog('Active STT identity cleared');
  }

  @override
  Future<void> clearActiveTtsIdentity() async {
    await _ensureInitialized();
    try {
      await _activeIdentities.clear(ActiveIdentityKind.tts);
      _activeTtsModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveTtsIdentity failed: $e');
      rethrow;
    }
    await _verifyInstallStorage('clearActiveTtsIdentity');
    edgeAiLog('Active TTS identity cleared');
  }

  // === Active Model Management ===

  ModelSpec? _activeInferenceModel;
  ModelSpec? _activeEmbeddingModel;
  ModelSpec? _activeSttModel;
  ModelSpec? _activeTtsModel;

  /// Gets the currently active inference model specification
  @override
  ModelSpec? get activeInferenceModel => _activeInferenceModel;

  /// Gets the currently active embedding model specification
  @override
  ModelSpec? get activeEmbeddingModel => _activeEmbeddingModel;

  /// Gets the currently active STT model specification
  @override
  ModelSpec? get activeSttModel => _activeSttModel;

  /// Gets the currently active TTS model specification
  @override
  ModelSpec? get activeTtsModel => _activeTtsModel;

  Future<void> _activateModel(ModelSpec spec) async {
    if (spec is InferenceModelSpec) {
      await _persistActiveInferenceIdentity(spec);
      _activeInferenceModel = spec;
      edgeAiLog('✅ Set active inference model: ${spec.name}');
    } else if (spec is EmbeddingModelSpec) {
      await setActiveEmbeddingModel(spec);
    } else if (spec is SttModelSpec) {
      await _persistActiveSttIdentity(spec);
      _activeSttModel = spec;
      edgeAiLog('✅ Set active STT model: ${spec.name}');
    } else if (spec is TtsModelSpec) {
      await _persistActiveTtsIdentity(spec);
      _activeTtsModel = spec;
      edgeAiLog('✅ Set active TTS model: ${spec.name}');
    } else {
      throw ArgumentError('Unknown ModelSpec type: ${spec.runtimeType}');
    }
    await (await _startedInstallStorage())?.recordActivated(spec);
    await _verifyInstallStorage('activate ${spec.name}');
  }

  @override
  Future<void> activateInstalledModel(ModelSpec spec) => _activateModel(spec);

  @visibleForTesting
  Future<void> setActiveEmbeddingModel(EmbeddingModelSpec spec) async {
    final mutation = _enqueueActiveEmbeddingIdentity(spec);
    final committed = await mutation.committed;
    if (committed) {
      _activeEmbeddingModel = spec;
      edgeAiLog('✅ Set active embedding model: ${spec.name}');
    }
  }

  @override
  void onActiveEmbeddingIdentityEnqueued(int generation) {}

  @override
  void onActiveEmbeddingIdentityCommitted(
    ActiveEmbeddingIdentityRecord record,
    int generation,
  ) {
    _clearActiveEmbeddingSpec();
  }

  @override
  void onActiveEmbeddingIdentityPoisoned() {
    _clearActiveEmbeddingSpec();
  }

  void _publishCommittedEmbeddingSpec(EmbeddingModelSpec spec, int _) {
    _activeEmbeddingModel = spec;
  }

  void _clearActiveEmbeddingSpec() {
    _activeEmbeddingModel = null;
  }

  Future<void> _persistActiveInferenceIdentity(InferenceModelSpec spec) async {
    try {
      // One write, so no reader can see half of it (#468) and no crash can
      // leave one model's filename next to another's type.
      await _activeIdentities.write(
        ActiveIdentityKind.inference,
        activeIdentityFieldsOf(spec),
      );
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveInferenceIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  ActiveEmbeddingIdentityMutation _enqueueActiveEmbeddingIdentity(
    EmbeddingModelSpec spec,
  ) => _activeEmbeddingIdentityCoordinator.enqueueOrThrow(
    ActiveEmbeddingIdentityRecord.fromSpec(spec),
  );

  Future<void> _persistActiveSttIdentity(SttModelSpec spec) async {
    try {
      // One write, so no reader can see half of it (#468) and no crash can
      // leave one model's filename next to another's type.
      await _activeIdentities.write(
        ActiveIdentityKind.stt,
        activeIdentityFieldsOf(spec),
      );
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveSttIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  Future<void> _persistActiveTtsIdentity(TtsModelSpec spec) async {
    try {
      // One write, so no reader can see half of it (#468) and no crash can
      // leave one model's filename next to another's type.
      await _activeIdentities.write(
        ActiveIdentityKind.tts,
        activeIdentityFieldsOf(spec),
      );
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveTtsIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  /// Gets storage statistics
  @override
  Future<Map<String, int>> getStorageStats() async {
    await _ensureInitialized();

    try {
      final stats = <String, int>{};

      // This release's records count as they always have, whether or not
      // the file is there, but each name once: a fromFile record's id and
      // its source's base name are one file. A newer version's record also
      // mentions names that are no file (a host, a date): of those, only
      // files in storage count.
      final known = (await _knownProtectedFiles()).toSet();
      final protectedFiles = {...known};
      for (final name in (await _foreignProtectedFiles()).toSet()) {
        if (known.contains(name)) continue;
        final path = await ModelFileSystemManager.getModelFilePath(name);
        if (File(path).existsSync()) protectedFiles.add(name);
      }
      int totalSize = 0;
      for (final filename in protectedFiles) {
        final path = await ModelFileSystemManager.getModelFilePath(filename);
        totalSize += await ModelFileSystemManager.getFileSize(path);
      }
      stats['protectedFiles'] = protectedFiles.length;
      stats['totalSizeBytes'] = totalSize;
      stats['totalSizeMB'] = (totalSize / (1024 * 1024)).round();

      // Get counts by type from ModelRepository
      final inferenceFiles = await getInstalledModels(
        ModelManagementType.inference,
      );
      final embeddingFiles = await getInstalledModels(
        ModelManagementType.embedding,
      );

      stats['inferenceModels'] = inferenceFiles.length;
      stats['embeddingModels'] =
          embeddingFiles.length ~/ 2; // Each embedding model has 2 files

      return stats;
    } catch (e) {
      edgeAiLog('UnifiedModelManager: Failed to get storage stats: $e');
      return {
        'protectedFiles': 0,
        'totalSizeBytes': 0,
        'totalSizeMB': 0,
        'inferenceModels': 0,
        'embeddingModels': 0,
      };
    }
  }

  /// Get information about orphaned files
  ///
  /// Returns list of files that don't have active downloads.
  /// These files can be safely deleted using cleanupStorage().
  @override
  Future<List<OrphanedFileInfo>> getOrphanedFiles() async {
    await _ensureInitialized();

    // Propagate real errors instead of returning an empty list: a failed scan
    // must not read as "no orphans" (which hides reclaimable multi-GB files).
    final protectedFiles = await _getProtectedFiles();
    return ModelFileSystemManager.getOrphanedFiles(
      protectedFiles: protectedFiles,
    );
  }

  /// Get storage statistics with orphaned file information
  @override
  Future<StorageStats> getStorageInfo() async {
    await _ensureInitialized();

    // Propagate real errors instead of laundering them into all-zero stats:
    // a scan failure must be distinguishable from "nothing installed" (0/0).
    final protectedFiles = await _getProtectedFiles();
    return ModelFileSystemManager.getStorageInfo(
      protectedFiles: protectedFiles,
    );
  }

  /// Clean up orphaned files
  ///
  /// ⚠️  This deletes files! Call getOrphanedFiles() first to see what will be deleted.
  ///
  /// Returns number of deleted files.
  @override
  Future<int> cleanupStorage() async {
    await _ensureInitialized();

    edgeAiLog('UnifiedModelManager: Cleaning up storage (explicit user call)');

    // Propagate real errors instead of returning 0: this is a destructive op,
    // and a mid-sweep failure that already deleted some files must not report
    // as "0 removed" (indistinguishable from "nothing to clean").
    final protectedFiles = await _getProtectedFiles();
    final deletedCount = await ModelFileSystemManager.cleanupOrphanedFiles(
      protectedFiles: protectedFiles,
      enableResumeDetection: true,
    );

    edgeAiLog('UnifiedModelManager: Cleaned up $deletedCount orphaned files');
    return deletedCount;
  }

  /// Get list of files that should NOT be deleted by cleanupStorage() /
  /// getOrphanedFiles() / getStorageInfo().
  ///
  /// Type-agnostic on purpose: it protects EVERY installed model (any
  /// [ModelManagementType]) via the repository, plus the active models' full
  /// file sets. It previously listed only inference + embedding, which silently
  /// relied on STT/TTS being mis-tagged `inference` — once #391 fixed that tag,
  /// stt/tts installs would have dropped out of the keep-set and been deleted by
  /// cleanupStorage(). Backing the installed set with the type-agnostic
  /// listInstalled() (via [_getAllProtectedFiles]) means a newly-added type can
  /// never silently fall out again.
  Future<List<String>> _getProtectedFiles() async {
    final protected = <String>[];

    try {
      // Active models' full file sets (model + tokenizer + companions) — all
      // modalities, not just inference/embedding.
      for (final active in [
        _activeInferenceModel,
        _activeEmbeddingModel,
        _activeSttModel,
        _activeTtsModel,
      ]) {
        if (active == null) continue;
        for (final file in active.files) {
          protected.add(file.filename);
        }
      }

      // All installed models, ANY type (ids from the repository).
      protected.addAll(await _getAllProtectedFiles());

      edgeAiLog(
        'UnifiedModelManager: Protected files count: ${protected.length}',
      );
    } catch (e) {
      // This keep-set is the SOLE gate for the destructive cleanupStorage() (and
      // for the reporting getOrphanedFiles/getStorageInfo). Returning the partial
      // set accumulated so far would let cleanup delete installed models it must
      // protect — so a failed enumeration must ABORT the caller, not launder into
      // an under-protective list. Matches the "propagate real errors" contract
      // those three callers already document.
      edgeAiLog('UnifiedModelManager: Failed to compute protected files: $e');
      rethrow;
    }

    return protected;
  }
}
