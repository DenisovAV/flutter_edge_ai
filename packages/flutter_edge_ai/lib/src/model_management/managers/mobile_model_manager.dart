part of '../../mobile/flutter_edge_ai_mobile.dart';

/// Main unified model manager that orchestrates all model operations
class MobileModelManager extends ModelFileManager
    implements
        DecisionSlot,
        ImageGenSlot,
        InstalledModelActivation,
        ActiveEmbeddingIdentityObserver,
        ForgetsInitialization {
  MobileModelManager({
    ActiveEmbeddingIdentityPersistence? activeEmbeddingIdentityPersistence,
  }) : _activeEmbeddingIdentityCoordinator =
           ActiveEmbeddingIdentityCoordinator.shared(
             activeEmbeddingIdentityPersistence ??
                 const SharedPreferencesActiveEmbeddingIdentityPersistence(),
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
  void forgetInitialization() => _initFuture = null;

  @override
  Future<void> ensureInitialized() => initialize();

  Future<void> _doInit() async {
    // Copies an earlier install replaced and could not delete yet; before any
    // restore, so none of them is in use. Never throws.
    await releasePendingCopies();
    // Decision F: an installation a backup restore brought back without its
    // files is uninstalled before any active model is restored from it.
    await dropUninstalledV2Installs();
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
      ('decision', _restoreActiveDecisionModel),
      ('imageGen', _restoreActiveImageGenModel),
    ]) {
      try {
        await restore();
      } catch (e, st) {
        // Said in release builds too; the stack trace is for debug builds.
        restoreNotice(
          'the active $kind model was not restored, starting without one: $e',
        );
        edgeAiLog('UnifiedModelManager: $kind restore failed at\n$st');
      }
    }
    edgeAiLog('UnifiedModelManager initialized');
    // Reclaim multi-GB download temp files orphaned by failed / cancelled /
    // process-killed downloads (#383). Fire-and-forget: it must never block or
    // fail app startup, and it self-delays past WorkManager rescheduling before
    // reading the "no active downloads" gate.
    unawaited(reclaimOrphanedDownloadTemps());
    // Part of the start where nothing waits for WorkManager: a lane step left
    // running when a widget test's zone ends would hold every later one.
    if (Platform.isAndroid) {
      unawaited(recoverV2Installs());
    } else {
      await recoverV2Installs();
    }
  }

  /// Install storage v2's decision F at start, before the restore of the
  /// active models. Never throws: a failure is said in release builds, and
  /// the recovery later drops what it would have.
  @visibleForTesting
  Future<void> dropUninstalledV2Installs() async {
    try {
      await ServiceRegistry.instance.v2Storage?.dropUninstalled();
    } catch (e, st) {
      warnInRelease(
        'Install storage: the start check of installs failed: $e',
        st,
      );
    }
  }

  /// Install storage v2's recovery at start (design 7.3), a lane step of
  /// this registry. On Android after [delay] and not awaited by the start, as
  /// the temp reclaim: a download WorkManager restores is not a task until
  /// then, and the sweep keeps only the parts of known tasks. The directories of the installs that
  /// run meanwhile are left. Never throws: a failure is logged, and the
  /// next start tries again.
  @visibleForTesting
  Future<void> recoverV2Installs({
    bool? isAndroid,
    Duration delay = const Duration(seconds: 5),
  }) async {
    try {
      if (isAndroid ?? Platform.isAndroid) await Future<void>.delayed(delay);
      // Read after the delay: a registry reset meanwhile has a new one.
      final v2 = ServiceRegistry.instance.v2Storage;
      if (v2 == null) return;
      await v2.recover();
    } catch (e, st) {
      warnInRelease('Install storage recovery failed: $e', st);
    }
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
  ///
  /// Tests pass [isAndroid] in place of `Platform.isAndroid`, [delay] in place
  /// of the 5 s startup delay and [recordsAndSweep] in place of the
  /// reconcile-and-sweep.
  ///
  /// After the delay it makes the one `resumeFromBackground()` of the isolate
  /// through [SmartDownloader.backgroundCompletions], with a listener
  /// attached, so the completions it replays are kept, not dropped (#873); an
  /// install that ran before this has already triggered it, and then this
  /// only waits. A replay that failed has not put the resume records back into
  /// storage, so their temps would not be kept and the sweep could delete a
  /// resumable partial download: then nothing is reclaimed this run.
  @visibleForTesting
  Future<void> reclaimOrphanedDownloadTemps({
    bool? isAndroid,
    Duration delay = const Duration(seconds: 5),
    Future<void> Function()? recordsAndSweep,
  }) async {
    // Temp-file lifecycle + `filesDir` location are Android-specific; on iOS the
    // resume data is opaque (not a temp path) and the leak doesn't apply.
    if (!(isAndroid ?? Platform.isAndroid)) return;
    try {
      // Let WorkManager finish re-registering any process-killed download so
      // the active-tasks gate below reflects reality (avoids racing — and then
      // deleting — a just-restarted download's temp on cold start).
      await Future<void>.delayed(delay);
      if (!await SmartDownloader.backgroundCompletions.reconcile()) {
        edgeAiLog('Download-temp reclaim skipped: the replay failed (#383)');
        return;
      }
      await (recordsAndSweep ?? _reclaimRecordsAndSweep)();
    } catch (e, st) {
      edgeAiLog('Orphaned download-temp reclaim failed (non-fatal): $e\n$st');
    }
  }

  /// Reconciles core's resume records and sweeps the orphaned temps (#383).
  /// Runs after [reclaimOrphanedDownloadTemps]'s replay.
  Future<void> _reclaimRecordsAndSweep() async {
    final downloader = FileDownloader();

    // Narrow the blanket gate to GENUINELY-RUNNING native tasks. A legacy
    // record re-materialized by resumeFromBackground() shows up as a *paused*
    // task; gating on "any active task" would let one stale paused record wedge
    // reclaim forever — exactly the R2 upgrade-mid-download scenario (#383).
    // ignore: invalid_use_of_visible_for_testing_member
    final storage = downloader.database.storage;
    final pausedIds = (await storage.retrieveAllPausedTasks())
        .map((t) => t.taskId)
        .toSet();
    final allIds = (await downloader.allTasks(allGroups: true))
        .map((t) => t.taskId)
        .toSet();
    final nativeRunningIds = allIds.difference(pausedIds);

    // Reconcile every group-scoped resume record against the current scheme,
    // BEFORE the blanket sweep. Purge legacy records (temp + resume/paused/db
    // state); keep current-scheme and still-running temps.
    final resumeData = await storage.retrieveAllResumeData();
    final keep = <String>{};
    for (final r in resumeData) {
      if (r.task.group != SmartDownloader.downloadGroup) continue;
      try {
        final expectedId = await currentSchemeTaskId(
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
        // Fail closed: a record not decided keeps its temp from the sweep
        // (deriving the current scheme's id reads path_provider).
        keep.add(r.tempFilepath);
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
  }

  /// Rehydrate `_activeInferenceModel` from the identity that
  /// the installer persisted on the previous run (#227).
  ///
  /// Without this, `isModelInstalled()` returns true after restart
  /// (because the file exists) but `getActiveModel()` throws —
  /// callers had to re-invoke `installModel()` every launch.
  Future<void> _restoreActiveInferenceModel() async {
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(
      prefs,
      ActiveIdentityKind.inference,
    );
    final picks =
        ActiveIdentityStore.isOneWrite(prefs, ActiveIdentityKind.inference)
        ? identity
        : null;
    final modelTypeName = identity?[PreferencesKeys.activeInferenceModelType];
    final fileTypeName = identity?[PreferencesKeys.activeInferenceFileType];
    final filename = identity?[PreferencesKeys.activeInferenceFilename];
    var installationId = identity?[PreferencesKeys.activeInstallationId];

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
    installationId ??= await _installationOfNames('inference', [
      filename,
      ?identity?[PreferencesKeys.activeInferenceLoraFilename],
    ]);

    if (fileType == ModelFileType.onnx && filename.contains('/')) {
      await _restoreActiveInferenceDirectory(
        filename,
        modelType,
        fileType,
        installationId,
      );
      return;
    }

    final filePath = await _activeFileLocation(
      filename,
      installationId,
      picked: _pickOf(
        picks?[PreferencesKeys.activeInferenceSource],
        'inference',
        filename,
      ),
    );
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
      loraPath = await _activeFileLocation(
        loraFilename,
        installationId,
        picked: _pickOf(
          picks?[PreferencesKeys.activeInferenceLoraSource],
          'inference',
          loraFilename,
        ),
      );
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

  /// Where the installed [filename] is, or null when it is not installed or
  /// not there. Installed means it has its own repository record. The file is
  /// the one the active identity's [picked] source names when that is a file
  /// the app picked with `fromFile` ([pickedFileLocation]): two roles can
  /// pick two files of one name, and the record names only the last pick.
  /// Any other file is found by its record, never by an identity, which can
  /// name another model's copy.
  ///
  /// By its record, where the engine opens it when the model is activated
  /// ([restoredFileLocation]): a file the app installed with `fromFile` in
  /// place, where it was recorded (on iOS, in the app's current container); a
  /// bundled resource in the iOS bundle, or core's copy of it on Android under
  /// its resource name; every other file is core's, in core's directory.
  /// Nothing else is tried: a file with the same name somewhere else is not
  /// this one. A file that is there but cannot be
  /// read still counts, so the engine's open reports why instead of the model
  /// quietly not being active — as long as it can be seen at all: one in a
  /// directory the app may no longer list reads as not there.
  Future<String?> _installedFileLocation(
    String filename, {
    ModelSource? picked,
  }) async {
    final record = await ServiceRegistry.instance.modelRepository.loadModel(
      filename,
    );
    if (record == null) {
      restoreNotice(
        '[ModelManager] active model restore: $filename has no install record',
      );
      return null;
    }
    // An identity that names no installation (2.8's, or a model the 2.8 path
    // installed) names 2.8 files: one of an install storage v2 installation
    // is another model's.
    if (record.v2Path != null) {
      restoreNotice(
        '[ModelManager] active model restore: $filename is now held by an '
        'install storage v2 installation the active identity does not name '
        '(or a 2.8 install of the name did not finish)',
      );
      return null;
    }
    final pickedLocation = await pickedFileLocation(record, picked);
    final location = pickedLocation ?? await restoredFileLocation(record);
    if (location == null ||
        !await ServiceRegistry.instance.fileSystemService.fileExists(
          location,
        )) {
      restoreNotice(
        pickedLocation == null
            ? '[ModelManager] active model restore: $filename is not on disk'
            : '[ModelManager] active model restore: $filename is not on '
                  'disk at $pickedLocation, the file its active identity '
                  'picked',
      );
      return null;
    }
    return location;
  }

  /// The installation an active identity that names none is restored from
  /// (PR 2c): when one of its [names] is held by install storage v2 (its 2.8
  /// copy taken over, or its record forgotten), the one installed
  /// installation of [role] listing all of them; null when its names are
  /// 2.8's, or when none or several do (the restore then says why).
  Future<String?> _installationOfNames(String role, List<String> names) async {
    final repository = ServiceRegistry.instance.modelRepository;
    for (final name in names) {
      if ((await repository.loadModel(name))?.v2Path != null) {
        return ServiceRegistry.instance.v2Storage?.installationListing(
          role,
          names,
        );
      }
    }
    return null;
  }

  /// The source an active identity recorded for a file, as it stored it;
  /// null when it stored none (an identity older than the field) or one this
  /// release cannot read.
  static ModelSource? _pickOf(String? encoded, String role, String file) {
    if (encoded == null) return null;
    final source = ModelSource.tryDecode(encoded);
    if (source == null) {
      // The value is not printed: it can be a URL with a token in it.
      restoreNotice(
        '[ModelManager] active $role restore: the source its identity stored '
        'for $file cannot be read; the file\'s record decides',
      );
    }
    return source;
  }

  /// Where the active model's file [name] is: in its installation
  /// [installationId] when its identity names one, and only there (null when
  /// that installation, or the file, is gone: never another model's file of
  /// the name); else by its record and the identity's [picked] source
  /// ([_installedFileLocation]).
  Future<String?> _activeFileLocation(
    String name,
    String? installationId, {
    ModelSource? picked,
  }) async {
    if (installationId == null) {
      return _installedFileLocation(name, picked: picked);
    }
    final files = await ServiceRegistry.instance.v2Storage?.filesOfInstallation(
      installationId,
    );
    if (files == null) {
      restoreNotice(
        '[ModelManager] active model restore: its installation '
        '$installationId is gone (uninstalled, or its files were not '
        'restored with the app\'s data)',
      );
      return null;
    }
    final path = files[name];
    if (path == null ||
        !await ServiceRegistry.instance.fileSystemService.fileExists(path)) {
      restoreNotice(
        '[ModelManager] active model restore: $name is missing from its '
        'installation $installationId',
      );
      return null;
    }
    return path;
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
    String? installationId,
  ) async {
    final slash = primaryFilename.indexOf('/');
    final modelId = primaryFilename.substring(0, slash);
    final primaryBare = primaryFilename.substring(slash + 1);

    // Its members, each with its source: from its own installation when
    // the identity names one (never another's of the names), else from the
    // records (2.8 files only).
    final Map<String, ModelSource> members;
    if (installationId != null) {
      final sources = await ServiceRegistry.instance.v2Storage
          ?.sourcesOfInstallation(installationId);
      if (sources == null) {
        restoreNotice(
          '[ModelManager] active directory model restore: its installation '
          '$installationId is gone — skipping',
        );
        return;
      }
      members = {
        for (final e in sources.entries)
          if (e.key.startsWith('$modelId/')) e.key: e.value,
      };
    } else {
      final repository = ServiceRegistry.instance.modelRepository;
      members = {
        for (final m in await repository.listInstalled())
          if (m.id.startsWith('$modelId/')) m.id: m.source,
      };
    }
    if (!members.containsKey(primaryFilename)) {
      restoreNotice(
        '[ModelManager] active directory model restore: "$primaryFilename" '
        'is not ${installationId == null ? 'recorded' : 'in its installation'} '
        '— skipping',
      );
      return;
    }

    // Every member must be physically present, or the model cannot load.
    for (final name in members.keys) {
      final p = await _activeFileLocation(name, installationId);
      if (p == null || !File(p).existsSync()) {
        restoreNotice(
          '[ModelManager] active directory model restore: $name cannot be '
          'used (above) — skipping',
        );
        return;
      }
    }

    DirectoryBundleFile toMember(MapEntry<String, ModelSource> m) =>
        DirectoryBundleFile.member(
          modelId: modelId,
          bareName: m.key.substring(modelId.length + 1),
          primaryName: primaryBare,
          source: m.value,
        );
    final bundle = <DirectoryBundleFile>[
      ...members.entries.where((m) => m.key == primaryFilename).map(toMember),
      ...members.entries.where((m) => m.key != primaryFilename).map(toMember),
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
  Future<void> _migrateLegacyCompanionForRestore({
    required String modelId,
    required String persistedFilename,
    required repo.ModelType repoType,
    required String prefsKey,
  }) async {
    final namespaced = FileNameUtils.namespaced(modelId, persistedFilename);
    // Already namespaced (post-refactor install) — nothing to migrate.
    if (namespaced == persistedFilename) return;

    final repository = ServiceRegistry.instance.modelRepository;
    // A newer version of the app holds either name: adopt nothing, rename
    // nothing, write no record over it.
    if (await repository.isUnknownRecord(persistedFilename) ||
        await repository.isUnknownRecord(namespaced)) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final original = await repository.loadModel(persistedFilename);
    // A name install storage v2 holds is no 2.8 companion to migrate.
    if (original?.v2Path != null) return;
    final current = await repository.loadModel(namespaced);
    if (current != null) {
      if (original != null &&
          original.source.encode() == current.source.encode()) {
        await ModelFileSystemManager.forgetExternalFile(persistedFilename);
        await repository.deleteModel(persistedFilename);
      }
      await prefs.setString(prefsKey, namespaced);
      return;
    }
    if (original == null) return;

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
        return;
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
    await repository.deleteModel(persistedFilename);
    await prefs.setString(prefsKey, namespaced);
    edgeAiLog(
      '[ModelManager] migrated legacy companion "$persistedFilename" -> '
      '"$namespaced" (install-identity-namespacing)',
    );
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
        final installationId =
            record.installationId ??
            await _installationOfNames('embedding', [
              record.modelFilename!,
              if (!record.isSelfContained) record.tokenizerFilename!,
            ]);
        final modelPath = await _activeFileLocation(
          record.modelFilename!,
          installationId,
          picked: _pickOf(
            record.modelSource,
            'embedding',
            record.modelFilename!,
          ),
        );
        if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
        String? tokenizerPath;
        if (!record.isSelfContained) {
          tokenizerPath = await _activeFileLocation(
            record.tokenizerFilename!,
            installationId,
            picked: _pickOf(
              record.tokenizerSource,
              'embedding',
              record.tokenizerFilename!,
            ),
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
    if (!tokenizerFilenameExplicit) {
      await _migrateLegacyCompanionForRestore(
        modelId: FileNameUtils.getBaseName(modelFilename),
        persistedFilename: tokenizerFilename,
        repoType: repo.ModelType.embedding,
        prefsKey: PreferencesKeys.activeEmbeddingTokenizerFilename,
      );
      if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    }
    final effectiveTokenizerFilename =
        prefs.getString(PreferencesKeys.activeEmbeddingTokenizerFilename) ??
        tokenizerFilename;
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
      // The record written here is followed at the next start, so an app
      // pick in it must be the file restored now. These keys were written
      // one by one and can pair a file name with another model's source; a
      // FileSource is replaced by the file the name's record found.
      ModelSource identitySource(String key, ModelSource restored) =>
          switch (ModelSource.tryDecode(prefs.getString(key) ?? '')) {
            null || FileSource() => restored,
            final original => original,
          };
      identitySpec = EmbeddingModelSpec(
        name: modelFilename,
        modelSource: identitySource(
          PreferencesKeys.activeEmbeddingSource,
          runtimeSpec.modelSource,
        ),
        tokenizerSource: identitySource(
          PreferencesKeys.activeEmbeddingTokenizerSource,
          runtimeSpec.tokenizerSource!,
        ),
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
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(prefs, ActiveIdentityKind.stt);
    final picks = ActiveIdentityStore.isOneWrite(prefs, ActiveIdentityKind.stt)
        ? identity
        : null;
    final modelFilename = identity?[PreferencesKeys.activeSttFilename];
    final tokenizerFilename =
        identity?[PreferencesKeys.activeSttTokenizerFilename];
    final sttModelTypeName = identity?[PreferencesKeys.activeSttModelType];
    var installationId = identity?[PreferencesKeys.activeInstallationId];

    if (modelFilename == null ||
        tokenizerFilename == null ||
        sttModelTypeName == null) {
      return;
    }
    installationId ??= await _installationOfNames('stt', [
      modelFilename,
      tokenizerFilename,
    ]);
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
    final modelPath = await _activeFileLocation(
      modelFilename,
      installationId,
      picked: _pickOf(
        picks?[PreferencesKeys.activeSttSource],
        'STT',
        modelFilename,
      ),
    );
    final tokenizerPath = await _activeFileLocation(
      tokenizerName,
      installationId,
      picked: _pickOf(
        picks?[PreferencesKeys.activeSttTokenizerSource],
        'STT',
        tokenizerFilename,
      ),
    );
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

  /// Mirror of [_restoreActiveSttModel] for the decision role: one file, read
  /// where its installation (or, installed on the 2.8 path, its record) has
  /// it.
  Future<void> _restoreActiveDecisionModel() async {
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(
      prefs,
      ActiveIdentityKind.decision,
    );
    final picks =
        ActiveIdentityStore.isOneWrite(prefs, ActiveIdentityKind.decision)
        ? identity
        : null;
    final name = identity?[PreferencesKeys.activeDecisionName];
    final filename = identity?[PreferencesKeys.activeDecisionFilename];
    if (name == null || filename == null) return;
    final installationId =
        identity?[PreferencesKeys.activeInstallationId] ??
        await _installationOfNames('decision', [filename]);
    final path = await _activeFileLocation(
      filename,
      installationId,
      picked: _pickOf(
        picks?[PreferencesKeys.activeDecisionSource],
        'decision',
        filename,
      ),
    );
    if (path == null) {
      restoreNotice(
        '[ModelManager] active decision restore: $filename is not installed '
        'or missing — skipping',
      );
      return;
    }
    _activeDecisionModel = DecisionModelSpec(
      name: name,
      files: [DecisionModelFile(source: FileSource(path), filename: filename)],
      variantId: identity?[PreferencesKeys.activeDecisionVariantId],
      catalogName: identity?[PreferencesKeys.activeDecisionCatalogName],
    );
    edgeAiLog('[ModelManager] restored active decision model: $name');
  }

  /// The active image generation model (design 12.3): an installation's
  /// files and roles from its manifest, as for TTS; a model the 2.8 path
  /// installed, each recorded file where its record has it.
  Future<void> _restoreActiveImageGenModel() async {
    final prefs = await SharedPreferences.getInstance();
    final (:record, :rejection) = ActiveImageGenIdentityRecord.decode(
      prefs.getString(PreferencesKeys.activeImageGenIdentityRecord),
    );
    if (rejection != null) {
      restoreNotice(
        '[ModelManager] active image generator restore: its record is '
        'refused, because $rejection — skipping',
      );
      return;
    }
    if (record == null) return;
    final installationId =
        record.installationId ??
        await _installationOfNames('imageGen', [
          for (final f in record.files) f.filename,
        ]);
    final files = <ImageGenModelFile>[];
    if (installationId != null) {
      final stored = await ServiceRegistry.instance.v2Storage?.storedManifest(
        installationId,
      );
      if (stored is! OwnManifest || stored.manifest.role != 'imageGen') {
        restoreNotice(
          '[ModelManager] active image generator restore: its installation '
          '$installationId is not an installed image generator — skipping',
        );
        return;
      }
      for (final f in stored.manifest.files) {
        final path = await _activeFileLocation(f.path, installationId);
        if (path == null) {
          restoreNotice(
            '[ModelManager] active image generator restore: ${f.path} of '
            'installation $installationId is missing — skipping',
          );
          return;
        }
        files.add(
          ImageGenModelFile(
            source: FileSource(path),
            filename: f.path,
            role: f.role == imageGenAutoRole ? null : ModelFileRole(f.role),
          ),
        );
      }
    } else {
      for (final f in record.files) {
        final path = await _activeFileLocation(
          f.filename,
          null,
          picked: f.source,
        );
        if (path == null) {
          restoreNotice(
            '[ModelManager] active image generator restore: ${f.filename} '
            'is not installed or missing — skipping',
          );
          return;
        }
        files.add(
          ImageGenModelFile(
            source: FileSource(path),
            filename: f.filename,
            role: f.role,
          ),
        );
      }
    }
    _activeImageGenModel = ImageGenModelSpec(
      name: record.name,
      files: files,
      variantId: record.variantId,
      catalogName: record.catalogName,
    );
    edgeAiLog('[ModelManager] restored active image generator: ${record.name}');
  }

  /// Mirror of [_restoreActiveSttModel] for TTS. A catalog variant installs
  /// its own list of files, which may differ from [TtsModelType.manifest];
  /// it is always an install storage v2 installation (`draftFor`).
  ///
  /// - An identity naming an install storage v2 installation: every file
  ///   that installation's manifest lists, in its order, from there only.
  /// - Otherwise (an install on the 2.8 path, whose files are always the
  ///   type's [TtsModelType.manifest]): each name of the manifest, resolved
  ///   from its repository record under its namespaced name
  ///   ([FileNameUtils.namespaced], as [TtsBundleFile.fromSource] names it at
  ///   install): a file used in place
  ///   (`fromFile`, or `fromBundled` on iOS) where it was installed from, the
  ///   rest in the managed directory.
  ///
  /// Every file must exist, or the role starts without an active model.
  Future<void> _restoreActiveTtsModel() async {
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(prefs, ActiveIdentityKind.tts);
    final name = identity?[PreferencesKeys.activeTtsName];
    final typeName = identity?[PreferencesKeys.activeTtsModelType];
    var installationId = identity?[PreferencesKeys.activeInstallationId];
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
    installationId ??= await _installationOfNames('tts', [
      for (final fn in ttsModelType.manifest)
        FileNameUtils.namespaced(ttsModelType.name, fn),
    ]);

    if (installationId != null) {
      final files = await ServiceRegistry.instance.v2Storage
          ?.filesOfInstallation(installationId);
      if (files == null || files.isEmpty) {
        restoreNotice(
          '[ModelManager] active TTS restore: its installation '
          '$installationId is not installed (uninstalled; a file of it gone, '
          'or not restored with the app\'s data, so the start dropped it; or '
          'written by a newer release) — skipping',
        );
        return;
      }
      // A voice's files are namespaced by its type (TtsBundleFile), so an
      // installation of another role or voice type names other files.
      final prefix = '${ttsModelType.name}__';
      if (!files.keys.every((f) => f.startsWith(prefix))) {
        restoreNotice(
          '[ModelManager] active TTS restore: its installation '
          '$installationId is not a voice of type ${ttsModelType.name} — skipping',
        );
        return;
      }
      final fs = ServiceRegistry.instance.fileSystemService;
      for (final MapEntry(key: file, value: path) in files.entries) {
        if (!await fs.fileExists(path)) {
          restoreNotice(
            '[ModelManager] active TTS restore: $file is missing from its '
            'installation $installationId — skipping',
          );
          return;
        }
      }
      _activeTtsModel = TtsModelSpec(
        name: name,
        sources: [for (final path in files.values) FileSource(path)],
        ttsModelType: ttsModelType,
      );
      edgeAiLog('[ModelManager] restored active TTS model: $name');
      return;
    }

    final bundle = ttsModelType.manifest;
    final fs = ServiceRegistry.instance.fileSystemService;
    final repository = ServiceRegistry.instance.modelRepository;
    final paths = <String>[];
    for (final fn in bundle) {
      final namespacedFn = FileNameUtils.namespaced(ttsModelType.name, fn);
      final String? p;
      try {
        // No record, not installed — whatever is left at its path.
        final record = await repository.loadModel(namespacedFn);
        // An identity naming no installation names 2.8 files: an install
        // storage v2 file of the name is another model's.
        p = record?.v2Path != null
            ? null
            : switch (record?.source) {
                null => null,
                FileSource(:final path) => await appFileLocationNow(path),
                BundledSource(:final resourceName) =>
                  await fs.getBundledResourcePath(resourceName),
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
      paths.add(p);
    }

    _activeTtsModel = TtsModelSpec(
      name: name,
      sources: [for (final p in paths) FileSource(p)],
      ttsModelType: ttsModelType,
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

  /// The replace policy's cleanup of background_downloader's tasks of a
  /// type but the names kept, when set: a host test has no downloader
  /// storage (it runs in an isolate of its own, through plugins).
  @visibleForTesting
  Future<void> Function(ModelManagementType type, Set<String> keep)?
  debugCleanupTasksOfType;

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
      await (debugCleanupTasksOfType ??
          (type, keep) =>
              _cleanupAllTasksOfType(type, keep: keep))(spec.type, own);

      // Delete all installed models of this type from ModelRepository
      final installedFiles = await getInstalledModels(spec.type);
      final registry = ServiceRegistry.instance;
      final repository = registry.modelRepository;

      for (final filename in installedFiles) {
        if (own.contains(filename)) continue;
        // A file a lease holds (`openModel`, a custom model's lease) stays,
        // as its uninstall is refused (design 6.2).
        if (ModelLeases.holdsRecord(filename)) {
          edgeAiLog('Kept $filename: a lease holds it');
          continue;
        }
        try {
          // Another model's 2.8 record beside a name install storage v2
          // holds (PR 2c keeps one there): it goes with its copy when it is
          // of this type and no active model reads that copy; otherwise it
          // stays, as the 2.8 model it is.
          if ((await repository.loadModel(filename))?.v2Path != null) {
            final v2 = registry.v2Storage!;
            final legacy = await v2.legacyRecordOf(filename);
            if (legacy != null &&
                legacy.type == _toRepoType(spec.type) &&
                !await _activeReadsLegacyCopy(filename, legacy)) {
              await v2.forgetLegacyRecord(filename);
            }
          }
          await _uninstallFile(filename, repository);
        } catch (e) {
          edgeAiLog('Failed to delete model file $filename: $e');
        }
      }

      // The built-in OS models of the role are installations too (design
      // 9.3): each goes, but the spec's own and the active one's, which a
      // failed install would leave without its installation.
      if (spec.type == ModelManagementType.inference) {
        final keep = {
          for (final model in [spec, activeInferenceModel])
            if (model case final InferenceModelSpec m
                when m.fileType == ModelFileType.builtIn)
              filelessCarrier(m),
        };
        final v2 = registry.v2Storage;
        for (final manifest in await v2?.manifests() ?? const []) {
          final carrier = filelessCarrierOf(manifest);
          if (carrier == null || keep.contains(carrier)) continue;
          try {
            await v2!.uninstallFileless({manifest.installationId});
          } on Exception catch (e) {
            warnInRelease(
              'Install storage: the replace policy could not uninstall the '
              'built-in model $carrier ($e); it stays installed.',
            );
          }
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
      // An installation with no file (design 11), then made active.
      await ServiceRegistry.instance.v2Storage?.publishFileless(spec);
      await _activateModel(spec);
      return;
    }
    await _ensureInitialized();
    // Seam rule B: a network or asset spec installs through install storage
    // v2 and replaces the installation of its slot once active, as the
    // builders do. The replace policy clears the type's other models after
    // that, new first, when a file was transferred or the spec was not
    // active yet (an earlier call published it, and its activation failed):
    // calling this again for the active model changes nothing.
    final v2 = ServiceRegistry.instance.v2Storage;
    if (v2 != null && await v2.draftFor(spec) != null) {
      final wasActive = await isActiveInstallation(this, spec);
      var transfers = false;
      final InstallationDraft? draft;
      try {
        draft = await installThroughV2(
          spec,
          expected: const {},
          active: activeModelsOf(this),
          beforeInstalling: (ready) async =>
              transfers = ready.length < spec.files.length,
        );
      } on ModelStorageException {
        rethrow;
      } on ModelException {
        rethrow;
      } catch (e) {
        // As the 2.8 path reports a failed install.
        throw ModelStorageException(
          'Failed to install ${spec.name}',
          e,
          '_ensureModelReady',
        );
      }
      await activateReplacing(this, spec, draft: draft);
      if ((transfers || !wasActive) &&
          spec.replacePolicy == ModelReplacePolicy.replace) {
        await _handleModelSwitching(spec);
      }
      return;
    }
    // A fromFile or bundled spec: the 2.8 path, as the builders take it.
    if (await prepareLegacyInstall(spec, check: () async {})) {
      await activateReplacing(this, spec, draft: null);
      return;
    }
    final release = await _ensureModelReadySpec(spec);

    // Set as active model (automatically routes by type)
    await _activateModel(spec);
    await release.run(this, spec);
  }

  /// Whether [spec] is downloaded through install storage v2 (seam rule
  /// B): every file from the network, and a draft for it. Throws what
  /// `draftFor` throws for a network spec it cannot hold.
  Future<bool> _downloadsThroughV2(ModelSpec spec) async {
    final v2 = ServiceRegistry.instance.v2Storage;
    return v2 != null &&
        spec.files.every((f) => f.source is NetworkSource) &&
        await v2.draftFor(spec) != null;
  }

  /// [spec] downloaded through install storage v2 and made active, as the
  /// builders do, with one progress event per file percent and a last one
  /// at 100 once it is active; [token] for every download.
  Stream<DownloadProgress> _downloadThroughV2(ModelSpec spec, {String? token}) {
    final total = spec.files.length;
    // A subscription cancelled before the publish stops the download and
    // activates nothing, as the 2.8 path's generator stopped; once
    // published, the install completes and is made active (decision J).
    // The cancel returns when the install has ended.
    final cancel = CancelToken();
    final ended = Completer<void>();
    final controller = StreamController<DownloadProgress>(
      onCancel: () {
        cancel.cancel('the download was cancelled');
        return ended.future;
      },
    );
    unawaited(() async {
      try {
        final draft = await installThroughV2(
          spec,
          expected: const {},
          active: activeModelsOf(this),
          token: token,
          cancelToken: cancel,
          progress: [
            for (var i = 0; i < total; i++)
              (int percent) => controller.add(
                DownloadProgress(
                  currentFileIndex: i,
                  totalFiles: total,
                  currentFileProgress: percent,
                  currentFileName: spec.files[i].filename,
                ),
              ),
          ],
        );
        await activateReplacing(this, spec, draft: draft);
        controller.add(
          DownloadProgress(
            currentFileIndex: total,
            totalFiles: total,
            currentFileProgress: 100,
            currentFileName: 'Complete',
          ),
        );
      } catch (e, st) {
        // The cancel's own end. Anything else after a cancel (the activation
        // of an install published meanwhile) has no listener left: said in
        // release builds.
        if (cancel.isCancelled) {
          if (CancelToken.isCancel(e)) return;
          warnInRelease(
            'Install storage: ${spec.name} after its download was '
            'cancelled: $e',
          );
          return;
        }
        // As the 2.8 path reports a failed download.
        controller.addError(
          e is ModelException || e is DownloadException
              ? e
              : ModelDownloadException(
                  'Failed to download model: ${spec.name}',
                  e,
                ),
          st,
        );
      } finally {
        ended.complete();
        await controller.close();
      }
    }());
    return controller.stream;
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
      if (await _downloadsThroughV2(spec)) {
        yield* _downloadThroughV2(spec, token: token);
        return;
      }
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
      if (await _downloadsThroughV2(spec)) {
        await _downloadThroughV2(spec, token: token).drain<void>();
        return;
      }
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

    try {
      final registry = ServiceRegistry.instance;
      final repository = registry.modelRepository;

      // The names install storage v2 holds before the uninstall, and the
      // sources of the spec's own installation: a 2.8 record beside such a
      // name is this spec's only from the same source and role (PR 2c keeps
      // another model's there).
      final v2Held = {
        for (final file in spec.files)
          if ((await repository.loadModel(file.filename))?.v2Path != null)
            file.filename,
      };
      final ownId = await registry.v2Storage?.installationOf(spec);
      final ownSources = ownId == null
          ? null
          : await registry.v2Storage?.sourcesOfInstallation(ownId);

      // The spec's own install storage v2 installation, and no other: one of
      // another model naming a file of it keeps its own copy.
      final ownV2 = await registry.v2Storage?.uninstall(spec) ?? const {};

      // A file another active model reads (an LLM and an embedder installed
      // from one URL share its record) stays, with its record: that model's
      // own uninstall removes it later.
      final read = {
        for (final model in [
          ?activeInferenceModel,
          ?activeEmbeddingModel,
          ?activeSttModel,
          ?activeTtsModel,
          ?activeDecisionModel,
          ?activeImageGenModel,
        ])
          // Another role's: this role's active model is the one going. A
          // built-in OS model reads no file: its spec's name is a carrier.
          if (model.type != spec.type && !readsNoFile(model))
            for (final file in model.files) file.filename,
      };
      var kept = false;
      for (final file in spec.files) {
        // A name is either 2.8 or install storage v2: one v2 holds is
        // another installation's (of another role: the spec's own went
        // above), and stays. A 2.8 record of one of its own names (left by
        // a process death before its install forgot it) goes with it.
        final record = await repository.loadModel(file.filename);
        if (record?.v2Path != null) {
          // Another installation answers for the name: a 2.8 record of this
          // spec's own beside it (a model PR 2c keeps there) goes alone.
          // Kept only while an active model reads that 2.8 copy itself, not
          // the installation's file of the name.
          final v2 = registry.v2Storage!;
          final legacy = await v2.legacyRecordOf(file.filename);
          if (legacy != null &&
              await _isSpecsRecord(spec, file, legacy, ownSources)) {
            // Another role's active model: this role's is the one going.
            if (!await _activeReadsLegacyCopy(
              file.filename,
              legacy,
              exceptType: spec.type,
            )) {
              await v2.forgetLegacyRecord(file.filename);
            }
          }
          continue;
        }
        if (record != null &&
            v2Held.contains(file.filename) &&
            !await _isSpecsRecord(spec, file, record, ownSources)) {
          continue;
        }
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
      if (!kept &&
          ownV2.isEmpty &&
          spec is InferenceModelSpec &&
          spec.directoryFiles != null) {
        final dirName = spec.directoryFiles!.first.filename.split('/').first;
        final dirPath = await ModelFileSystemManager.getModelFilePath(dirName);
        final dir = Directory(dirPath);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }

      edgeAiLog('UnifiedModelManager: Model deleted - ${spec.name}');
    } catch (e) {
      edgeAiLog(
        'UnifiedModelManager: Failed to delete model - ${spec.name}: $e',
      );
      throw ModelStorageException(
        'Failed to delete model: ${spec.name}',
        e,
        'deleteModel',
      );
    }
  }

  /// Whether an active model, of another type than [exceptType], reads the
  /// 2.8 copy of [legacy] (the record of [name]) itself.
  Future<bool> _activeReadsLegacyCopy(
    String name,
    repo.ModelInfo legacy, {
    ModelManagementType? exceptType,
  }) async {
    final at = await restoredFileLocation(legacy);
    return [
      ?activeInferenceModel,
      ?activeEmbeddingModel,
      ?activeSttModel,
      ?activeTtsModel,
      ?activeDecisionModel,
      ?activeImageGenModel,
    ].any(
      (m) =>
          m.type != exceptType &&
          m.files.any(
            (f) =>
                f.filename == name &&
                f.source is FileSource &&
                (f.source as FileSource).path == at,
          ),
    );
  }

  /// Whether the 2.8 [record] of [file]'s name is [spec]'s own: of its role,
  /// and from its source (the file's, its installation's [ownSources], or
  /// the record's own location a restored spec's file names).
  Future<bool> _isSpecsRecord(
    ModelSpec spec,
    ModelFile file,
    repo.ModelInfo record,
    Map<String, ModelSource>? ownSources,
  ) async {
    if (record.type != _toRepoType(spec.type)) return false;
    if (sameModelSource(file.source, record.source)) return true;
    if (ownSources?[file.filename] case final source?
        when sameModelSource(source, record.source)) {
      return true;
    }
    return switch (file.source) {
      FileSource(:final path) => path == await restoredFileLocation(record),
      _ => false,
    };
  }

  repo.ModelType _toRepoType(ModelManagementType type) => switch (type) {
    ModelManagementType.inference => repo.ModelType.inference,
    ModelManagementType.embedding => repo.ModelType.embedding,
    ModelManagementType.stt => repo.ModelType.stt,
    ModelManagementType.tts => repo.ModelType.tts,
    ModelManagementType.decision => repo.ModelType.decision,
    ModelManagementType.custom => repo.ModelType.custom,
    ModelManagementType.imageGen => repo.ModelType.imageGen,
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
    // The files of the spec's own install storage v2 installation: another
    // installed later may answer for a name.
    final ownFiles = await registry.v2Storage?.filesOf(spec);

    for (final file in spec.files) {
      // Get path based on source type
      final String path;
      if (ownFiles?[file.filename] case final own?) {
        path = own;
      } else if (file is DirectoryBundleFile) {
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
  ///   resourceName: 'gemma3-270m-it-q8.litertlm',
  ///   fileType: ModelFileType.litertlm,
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
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.inference);
      _activeInferenceModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveInferenceIdentity failed: $e');
      rethrow;
    }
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
    edgeAiLog('Active embedding identity cleared');
  }

  @override
  Future<void> clearActiveSttIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.stt);
      _activeSttModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveSttIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('Active STT identity cleared');
  }

  @override
  Future<void> clearActiveTtsIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.tts);
      _activeTtsModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveTtsIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('Active TTS identity cleared');
  }

  @override
  Future<void> clearActiveDecisionIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.decision);
      _activeDecisionModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveDecisionIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('Active decision identity cleared');
  }

  @override
  Future<void> clearActiveImageGenIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(PreferencesKeys.activeImageGenIdentityRecord);
      _activeImageGenModel = null;
    } catch (e) {
      edgeAiLog('[ModelManager] clearActiveImageGenIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('Active image generation identity cleared');
  }

  // === Active Model Management ===

  ModelSpec? _activeInferenceModel;
  ModelSpec? _activeEmbeddingModel;
  ModelSpec? _activeSttModel;
  ModelSpec? _activeTtsModel;
  ModelSpec? _activeDecisionModel;
  ModelSpec? _activeImageGenModel;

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

  /// Gets the currently active decision model specification
  @override
  ModelSpec? get activeDecisionModel => _activeDecisionModel;

  /// Gets the currently active image generation model specification
  @override
  ModelSpec? get activeImageGenModel => _activeImageGenModel;

  /// Makes [spec] the active model of its role, as one lifecycle lane step.
  Future<void> _activateModel(
    ModelSpec spec, {
    Future<void> Function()? guard,
  }) => runActivationStep(
    spec,
    activate: () => _setActiveModel(spec),
    guard: guard,
  );

  Future<void> _setActiveModel(ModelSpec spec) async {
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
    } else if (spec is DecisionModelSpec) {
      await _persistActiveDecisionIdentity(spec);
      _activeDecisionModel = spec;
      edgeAiLog('✅ Set active decision model: ${spec.name}');
    } else if (spec is ImageGenModelSpec) {
      await _persistActiveImageGenIdentity(spec);
      _activeImageGenModel = spec;
      edgeAiLog('✅ Set active image generator: ${spec.name}');
    } else {
      throw ArgumentError('Unknown ModelSpec type: ${spec.runtimeType}');
    }
  }

  @override
  Future<void> activateInstalledModel(
    ModelSpec spec, {
    Future<void> Function()? guard,
  }) => _activateModel(spec, guard: guard);

  @visibleForTesting
  Future<void> setActiveEmbeddingModel(EmbeddingModelSpec spec) async {
    final installationId = await ServiceRegistry.instance.v2Storage
        ?.installationOf(spec);
    final mutation = _enqueueActiveEmbeddingIdentity(spec, installationId);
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
      final filename = spec.files
          .firstWhere(
            (f) => f.prefsKey == PreferencesKeys.installedModelFileName,
          )
          .filename;
      final lora = spec.files
          .where((f) => f.prefsKey == PreferencesKeys.installedLoraFileName)
          .firstOrNull;
      final installationId = await ServiceRegistry.instance.v2Storage
          ?.installationOf(spec);
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.inference, {
        PreferencesKeys.activeInstallationId: ?installationId,
        PreferencesKeys.activeInferenceModelType: spec.modelType.name,
        PreferencesKeys.activeInferenceFileType: spec.fileType.name,
        PreferencesKeys.activeInferenceFilename: filename,
        PreferencesKeys.activeInferenceSource: spec.modelSource.encode(),
        if (lora != null) ...{
          PreferencesKeys.activeInferenceLoraFilename: lora.filename,
          PreferencesKeys.activeInferenceLoraSource: lora.source.encode(),
        },
      });
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveInferenceIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  ActiveEmbeddingIdentityMutation _enqueueActiveEmbeddingIdentity(
    EmbeddingModelSpec spec,
    String? installationId,
  ) => _activeEmbeddingIdentityCoordinator.enqueueOrThrow(
    ActiveEmbeddingIdentityRecord.fromSpec(
      spec,
      installationId: installationId,
    ),
  );

  Future<void> _persistActiveSttIdentity(SttModelSpec spec) async {
    try {
      final modelFile = spec.files.firstWhere(
        (f) => f.prefsKey == PreferencesKeys.sttModelFile,
      );
      final tokenizerFile = spec.files.firstWhere(
        (f) => f.prefsKey == PreferencesKeys.sttTokenizerFile,
      );
      final installationId = await ServiceRegistry.instance.v2Storage
          ?.installationOf(spec);
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.stt, {
        PreferencesKeys.activeInstallationId: ?installationId,
        PreferencesKeys.activeSttFilename: modelFile.filename,
        PreferencesKeys.activeSttTokenizerFilename: tokenizerFile.filename,
        PreferencesKeys.activeSttModelType: spec.sttModelType.name,
        PreferencesKeys.activeSttSource: spec.modelSource.encode(),
        PreferencesKeys.activeSttTokenizerSource: spec.tokenizerSource.encode(),
      });
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveSttIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  Future<void> _persistActiveDecisionIdentity(DecisionModelSpec spec) async {
    try {
      final file = spec.files.single;
      final installationId = await ServiceRegistry.instance.v2Storage
          ?.installationOf(spec);
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.decision, {
        PreferencesKeys.activeInstallationId: ?installationId,
        PreferencesKeys.activeDecisionName: spec.name,
        PreferencesKeys.activeDecisionFilename: file.filename,
        PreferencesKeys.activeDecisionSource: file.source.encode(),
        PreferencesKeys.activeDecisionVariantId: ?spec.variantId,
        PreferencesKeys.activeDecisionCatalogName: ?spec.catalogName,
      });
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveDecisionIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  Future<void> _persistActiveImageGenIdentity(ImageGenModelSpec spec) async {
    try {
      final installationId = await ServiceRegistry.instance.v2Storage
          ?.installationOf(spec);
      final prefs = await SharedPreferences.getInstance();
      final record = ActiveImageGenIdentityRecord.fromSpec(
        spec,
        installationId: installationId,
      );
      if (!await prefs.setString(
        PreferencesKeys.activeImageGenIdentityRecord,
        record.encode(),
      )) {
        throw StateError('the active image generator was not stored');
      }
    } catch (e, stackTrace) {
      edgeAiLog('[ModelManager] persistActiveImageGenIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  Future<void> _persistActiveTtsIdentity(TtsModelSpec spec) async {
    try {
      final installationId = await ServiceRegistry.instance.v2Storage
          ?.installationOf(spec);
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.tts, {
        PreferencesKeys.activeInstallationId: ?installationId,
        PreferencesKeys.activeTtsName: spec.name,
        PreferencesKeys.activeTtsModelType: spec.ttsModelType.name,
      });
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
    final stats = await ModelFileSystemManager.getStorageInfo(
      protectedFiles: protectedFiles,
    );
    // The files of install storage v2's installations, under its own root.
    var files = 0;
    var bytes = 0;
    for (final record
        in await ServiceRegistry.instance.modelRepository.listInstalled()) {
      final file = record.v2Path == null ? null : File(record.v2Path!);
      if (file == null || !await file.exists()) continue;
      files++;
      bytes += await file.length();
    }
    return StorageStats(
      totalFiles: stats.totalFiles + files,
      totalSizeBytes: stats.totalSizeBytes + bytes,
      orphanedFiles: stats.orphanedFiles,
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
        _activeDecisionModel,
        _activeImageGenModel,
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
