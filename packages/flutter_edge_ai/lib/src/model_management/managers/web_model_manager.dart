import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_active_identity_persistence.dart';
import 'package:flutter_edge_ai/src/model_management/storage/active_identity_persistence.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/model_activation.dart';
import 'package:flutter_edge_ai/src/model_management/restored_filename.dart';
import 'package:flutter_edge_ai/src/model_management/web_stored_bytes.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeModelsOf;
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';

/// Web Model Manager - Modern API Facade Pattern
///
/// Phase 5 Complete: This class now delegates all model management to the
/// Modern API (ServiceRegistry + Handlers + Repository) instead of manually
/// managing state. All methods are thin facades over the Modern API.
///
/// Architecture:
/// - OLD: Manual state maps (_installedModels, _modelPaths, etc.)
/// - NEW: Delegates to ServiceRegistry.instance → handlers → repository
///
/// Benefits:
/// - Single source of truth (repository)
/// - No code duplication
/// - Platform-agnostic (same pattern as MobileModelManager)
/// - Easier to maintain and test
class WebModelManager extends ModelFileManager
    implements InstalledModelActivation, ActiveEmbeddingIdentityObserver {
  WebModelManager({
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
  /// initialization; a restore failure degrades to "no active model" rather
  /// than throwing, so a corrupt/unreadable prefs state never blocks app
  /// startup (#314 follow-up). The cached future always completes normally.
  Future<void>? _initFuture;

  /// Initializes the web model manager. Idempotent and concurrency-safe.
  Future<void> initialize() => _initFuture ??= _doInit();

  @override
  Future<void> ensureInitialized() => initialize();

  Future<void> _doInit() async {
    // Best-effort restore, one kind at a time: a failure must not abort app
    // startup, nor cost the other kinds their active model. (#314 follow-up;
    // mirrors MobileModelManager.)
    for (final (kind, restore) in [
      ('inference', _restoreActiveInferenceModel),
      ('embedding', _restoreActiveEmbeddingModel),
      ('stt', _restoreActiveSttModel),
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
        edgeAiLog('WebModelManager: $kind restore failed at\n$st');
      }
    }
    await _startInstallStorage();
    edgeAiLog('WebModelManager initialized');
  }

  /// A restore skipped because a file or its record is gone: said in release
  /// builds too ([restoreNotice]), except under [WebStorageMode.none], where
  /// no file outlives a page load while the active identities do, so every
  /// load skips and that is expected. A record that cannot be read (an
  /// unknown type, a malformed source) is [restoreNotice] in every mode.
  void _restoreSkipped(String message) {
    if (ServiceRegistry.instance.webStorageMode == WebStorageMode.none) {
      edgeAiLog(message);
    } else {
      restoreNotice(message);
    }
  }

  /// Rehydrate `_activeInferenceModel` from the identity persisted by a
  /// prior installation (#227). The Web `getModelFilePaths` flow
  /// resolves to a real blob/Cache-API URL based on `spec.modelSource`, so
  /// we have to recover the original ModelSource (not just a filename).
  Future<void> _restoreActiveInferenceModel() async {
    final identity = await _activeIdentities.read(ActiveIdentityKind.inference);
    final modelTypeName = identity?[PreferencesKeys.activeInferenceModelType];
    final fileTypeName = identity?[PreferencesKeys.activeInferenceFileType];
    final filename = identity?[PreferencesKeys.activeInferenceFilename];
    final sourceEncoded = identity?[PreferencesKeys.activeInferenceSource];

    if (modelTypeName == null ||
        fileTypeName == null ||
        filename == null ||
        sourceEncoded == null) {
      return;
    }

    final ModelType modelType;
    final ModelFileType fileType;
    try {
      modelType = ModelType.values.byName(modelTypeName);
      fileType = ModelFileType.values.byName(fileTypeName);
    } catch (e) {
      restoreNotice(
        '[WebModelManager] active model restore: unknown enum value — skipping',
      );
      return;
    }

    final source = ModelSource.tryDecode(sourceEncoded);
    if (source == null) {
      restoreNotice(
        '[WebModelManager] active model restore: malformed source — skipping',
      );
      return;
    }

    if (fileType == ModelFileType.builtIn || fileType == ModelFileType.onnx) {
      // Both are FILELESS on web: built-in OS models (Gemini Nano via the
      // Chrome Prompt API) and ONNX web text generation (flutter_edge_ai_onnx's
      // Transformers.js arm) install no file — `InferenceInstallationBuilder`
      // bypasses SourceHandlers/the repository for these fileTypes, so nothing
      // was ever `repository.saveModel()`-ed and the `repo.isInstalled` gate
      // below would always be false, incorrectly skipping the restore on every
      // page reload. Reconstruct the identity carrier directly from the
      // persisted source (a bundled carrier for built-in; the HF repo id for
      // ONNX), mirroring `MobileModelManager._restoreActiveInferenceModel`.
      _activeInferenceModel = InferenceModelSpec(
        name: filename,
        modelSource: source,
        modelType: modelType,
        fileType: fileType,
      );
      edgeAiLog(
        '[WebModelManager] restored active fileless '
        '(${fileType.name}) model: $filename',
      );
      return;
    }

    // The LoRA is part of what was activated, as on mobile: restoring the
    // model without it would load it with no adapter and no error. Its
    // source is read before any file is looked for, as the embedding and STT
    // restores read theirs: a record that cannot be read is reported in
    // every storage mode, also when the files are gone (as under
    // WebStorageMode.none, after every page load).
    final loraFilename = identity?[PreferencesKeys.activeInferenceLoraFilename];
    ModelSource? loraSource;
    if (loraFilename != null) {
      final loraEncoded = identity?[PreferencesKeys.activeInferenceLoraSource];
      if (loraEncoded == null) {
        restoreNotice(
          '[WebModelManager] active model restore: the LoRA of $filename '
          '($loraFilename) is recorded without its source — skipping',
        );
        return;
      }
      loraSource = ModelSource.tryDecode(loraEncoded);
      if (loraSource == null) {
        restoreNotice(
          '[WebModelManager] active model restore: the LoRA of $filename '
          '($loraFilename) has a malformed source — skipping',
        );
        return;
      }
    }

    // Verify the underlying file is still installed in the Web repository
    // before we set it active — otherwise getModelFilePaths() will throw
    // later on the first getActiveModel() call.
    final repo = ServiceRegistry.instance.modelRepository;
    if (!await repo.isInstalled(filename)) {
      _restoreSkipped(
        '[WebModelManager] active model restore: $filename not in repository — skipping',
      );
      return;
    }

    if (loraFilename != null) {
      if (!await repo.isInstalled(loraFilename)) {
        _restoreSkipped(
          '[WebModelManager] active model restore: the LoRA of $filename '
          '($loraFilename) is not installed — skipping',
        );
        return;
      }
    }

    _activeInferenceModel = InferenceModelSpec(
      name: filename,
      modelSource: source,
      loraSource: loraSource,
      modelType: modelType,
      fileType: fileType,
      // The name it was installed under: `fromNetwork(filename:)` keeps the
      // file under a name other than the URL's, and the install is recorded
      // by that name. A name that is the URL's own was never checked as a
      // name of its own, and is not now.
      filename: renamedFrom(source, filename),
    );
    edgeAiLog('[WebModelManager] restored active inference model: $filename');
  }

  /// A plain tokenizer record a companion migration could not delete (item
  /// 35), still there once the embedder has an identity record of the
  /// namespaced name: deleted on the record path too, under the migration's
  /// own condition (the same source). A failure is said, as there.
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
    // No file was moved on the web (the migration re-keys the record and
    // re-registers the URL; both names read the same stored bytes), so there
    // is no move to check, unlike natively.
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

  /// Web mirror of `MobileModelManager._migrateLegacyCompanionForRestore`: on
  /// upgrade, re-key a pre-refactor (plain-named) COMPANION to its namespaced
  /// install identity so the namespaced `.files` lookup in `getModelFilePaths`
  /// / `isModelInstalled` resolves (both gate on `repository.isInstalled` per
  /// spec file). Web has no filesystem rename (`adoptLegacyFile` is a
  /// deliberate no-op), so this re-keys the repository metadata — re-registering
  /// the existing blob URL under the new key so the bytes are reused, not
  /// re-fetched — and rewrites the persisted active filename.
  ///
  /// Safe for the same reason as the mobile helper: RESTORE targets a single
  /// KNOWN active model, so [modelId] unambiguously identifies the owner (the
  /// pre-refactor collision meant only the last-installed = active model's file
  /// could exist under the plain name). Returns the filename to gate on going
  /// forward (namespaced if migrated or already namespaced; unchanged plain
  /// when there is nothing to migrate — the caller's `isInstalled` gate then
  /// reports it missing).
  Future<({String name, bool retry})> _migrateLegacyCompanionForRestore({
    required String modelId,
    required String persistedFilename,
    required ModelSource source,
    required repo.ModelType repoType,
    required String prefsKey,
  }) async {
    final namespaced = FileNameUtils.namespaced(modelId, persistedFilename);
    if (namespaced == persistedFilename) {
      return (name: persistedFilename, retry: false);
    }

    final repository = ServiceRegistry.instance.modelRepository;
    // A newer version of the app holds either name: migrate nothing, write no
    // record over it (isInstalled is false for its record, which a migration
    // would otherwise read as a free name).
    if (await repository.isUnknownRecord(persistedFilename) ||
        await repository.isUnknownRecord(namespaced)) {
      return (name: persistedFilename, retry: false);
    }
    final plainInstalled = await repository.isInstalled(persistedFilename);
    final namespacedInstalled = await repository.isInstalled(namespaced);
    if (!plainInstalled && !namespacedInstalled) {
      return (
        name: persistedFilename,
        retry: false,
      ); // nothing on record to migrate
    }

    // Re-key the repository entry — skip the write if a prior run already
    // created it (no-clobber). Crucially we do NOT early-return on
    // namespacedInstalled: the cleanup below (drop the stale plain row + rewrite
    // prefs) must still run so an interruption between saveModel and those steps
    // self-heals on the next launch, matching the mobile helper. Otherwise a
    // web tab closed mid-migration would leave the plain row orphaned forever
    // (double-counting in getStorageStats) and prefs stuck on the plain name.
    if (!namespacedInstalled) {
      final fs = ServiceRegistry.instance.fileSystemService;
      if (fs is WebFileSystemService) {
        final url = fs.getUrl(persistedFilename);
        if (url != null) fs.registerUrl(namespaced, url);
      }
      await repository.saveModel(
        repo.ModelInfo(
          id: namespaced,
          source: source,
          installedAt: DateTime.now(),
          sizeBytes: await fs.getFileSize(persistedFilename),
          type: repoType,
          hasLoraWeights: false,
        ),
      );
      edgeAiLog(
        '[WebModelManager] migrated legacy companion "$persistedFilename" -> '
        '"$namespaced" (install-identity-namespacing)',
      );
    }
    if (plainInstalled &&
        !await _deleteMigratedCompanion(repository, persistedFilename)) {
      return (name: namespaced, retry: true);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, namespaced);
    return (name: namespaced, retry: false);
  }

  Future<void> _restoreActiveEmbeddingModel() async {
    final lease = await _activeEmbeddingIdentityCoordinator.readLease();
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    final encodedRecord = lease.encodedRecord;
    if (encodedRecord != null) {
      final decoded = ActiveEmbeddingIdentityRecord.decode(encodedRecord);
      final record = decoded.record;
      if (record != null) {
        if (!record.active) return;
        final repository = ServiceRegistry.instance.modelRepository;
        final modelInstalled = await repository.isInstalled(
          record.modelFilename!,
        );
        if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
        // A record with no tokenizer file (schema v2, a container; schema v3,
        // a file its backend reads without one).
        final tokenizerInstalled =
            record.isSelfContained ||
            await repository.isInstalled(record.tokenizerFilename!);
        if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
        if (!modelInstalled || !tokenizerInstalled) {
          _restoreSkipped(
            '[WebModelManager] active embedding record: file missing — skipping',
          );
          return;
        }
        if (!record.isSelfContained) {
          await _dropLeftoverPlainCompanion(
            record.modelFilename!,
            record.tokenizerFilename!,
          );
        }
        final restoredSpec = record.toSpec();
        if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
        _publishCommittedEmbeddingSpec(restoredSpec, lease.generation);
        edgeAiLog(
          '[WebModelManager] restored active embedding record: '
          '${record.modelFilename}',
        );
        return;
      }
      edgeAiLog(
        '[WebModelManager] active embedding record malformed or unsupported — '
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
    final modelSourceEncoded = prefs.getString(
      PreferencesKeys.activeEmbeddingSource,
    );
    final tokenizerSourceEncoded = prefs.getString(
      PreferencesKeys.activeEmbeddingTokenizerSource,
    );

    if (modelFilename == null ||
        tokenizerFilename == null ||
        modelSourceEncoded == null ||
        tokenizerSourceEncoded == null) {
      return;
    }

    final modelSource = ModelSource.tryDecode(modelSourceEncoded);
    final tokenizerSource = ModelSource.tryDecode(tokenizerSourceEncoded);
    if (modelSource == null || tokenizerSource == null) {
      restoreNotice(
        '[WebModelManager] active embedding restore: malformed source — skipping',
      );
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
    // pre-namespacing migration. Explicit artifact identities are already
    // authoritative and must not be re-keyed from their basename.
    final migrated = tokenizerFilenameExplicit
        ? (name: tokenizerFilename, retry: false)
        : await _migrateLegacyCompanionForRestore(
            modelId: FileNameUtils.getBaseName(modelFilename),
            persistedFilename: tokenizerFilename,
            source: tokenizerSource,
            repoType: repo.ModelType.embedding,
            prefsKey: PreferencesKeys.activeEmbeddingTokenizerFilename,
          );
    final effectiveTokenizerFilename = migrated.name;
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;

    final repository = ServiceRegistry.instance.modelRepository;
    final modelInstalled = await repository.isInstalled(modelFilename);
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    final tokenizerInstalled = await repository.isInstalled(
      effectiveTokenizerFilename,
    );
    if (!_activeEmbeddingIdentityCoordinator.isLeaseCurrent(lease)) return;
    if (!modelInstalled || !tokenizerInstalled) {
      _restoreSkipped(
        '[WebModelManager] active embedding restore: file missing — skipping',
      );
      return;
    }

    // The 2.3 spec rules can refuse what 2.2 wrote under these keys (a
    // .litertlm paired with a tokenizer). Fail closed and say why, as the
    // record path does — never let it escape and skip the restores after it.
    final EmbeddingModelSpec restoredSpec;
    try {
      restoredSpec = EmbeddingModelSpec(
        name: modelFilename,
        modelSource: modelSource,
        tokenizerSource: tokenizerSource,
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
    // The plain record could not be deleted: no identity record over the
    // plain keys, so the next start migrates again and deletes it.
    if (migrated.retry) {
      _publishCommittedEmbeddingSpec(restoredSpec, lease.generation);
      return;
    }
    final mutation = _activeEmbeddingIdentityCoordinator.enqueueOrThrow(
      ActiveEmbeddingIdentityRecord.fromSpec(restoredSpec),
    );
    final committed = await mutation.committed;
    if (committed) {
      _publishCommittedEmbeddingSpec(restoredSpec, mutation.generation);
    }
    edgeAiLog(
      '[WebModelManager] restored active embedding model: $modelFilename',
    );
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
    final modelSourceEncoded = identity?[PreferencesKeys.activeSttSource];
    final tokenizerSourceEncoded =
        identity?[PreferencesKeys.activeSttTokenizerSource];

    if (modelFilename == null ||
        tokenizerFilename == null ||
        sttModelTypeName == null ||
        modelSourceEncoded == null ||
        tokenizerSourceEncoded == null) {
      return;
    }
    // Keys written one by one by an older release can come from two models.
    if (!ActiveIdentityStore.sttModelMatchesSource(
      modelFilename,
      modelSourceEncoded,
    )) {
      restoreNotice(
        '[WebModelManager] active STT restore: the stored source is not '
        '$modelFilename — skipping',
      );
      return;
    }

    final SttModelType sttModelType;
    try {
      sttModelType = SttModelType.values.byName(sttModelTypeName);
    } catch (e) {
      restoreNotice(
        '[WebModelManager] active STT restore: unknown SttModelType ($sttModelTypeName) — skipping',
      );
      return;
    }

    final modelSource = ModelSource.tryDecode(modelSourceEncoded);
    final tokenizerSource = ModelSource.tryDecode(tokenizerSourceEncoded);
    if (modelSource == null || tokenizerSource == null) {
      restoreNotice(
        '[WebModelManager] active STT restore: malformed source — skipping',
      );
      return;
    }

    // The model weight keeps its plain basename (only companions are
    // namespaced); migrate a pre-refactor plain tokenizer to its namespaced
    // repo identity so the reconstructed spec's namespaced .files lookup finds
    // it. No-op for post-refactor installs.
    final effectiveTokenizerFilename = (await _migrateLegacyCompanionForRestore(
      modelId: FileNameUtils.getBaseName(modelFilename),
      persistedFilename: tokenizerFilename,
      source: tokenizerSource,
      repoType: repo.ModelType.stt,
      prefsKey: PreferencesKeys.activeSttTokenizerFilename,
    )).name;

    final repository = ServiceRegistry.instance.modelRepository;
    if (!await repository.isInstalled(modelFilename) ||
        !await repository.isInstalled(effectiveTokenizerFilename)) {
      _restoreSkipped(
        '[WebModelManager] active STT restore: file missing — skipping',
      );
      return;
    }

    _activeSttModel = SttModelSpec(
      name: modelFilename,
      modelSource: modelSource,
      tokenizerSource: tokenizerSource,
      sttModelType: sttModelType,
    );
    edgeAiLog('[WebModelManager] restored active STT model: $modelFilename');
  }

  /// Checks if a model is installed
  ///
  /// Phase 5.3: Delegates to Modern API (ModelRepository) instead of
  /// checking manual state (_modelPaths, _loadCompleters).
  @override
  Future<bool> isModelInstalled(ModelSpec spec) async {
    await _ensureInitialized();

    // Phase 5: Delegate to Modern API
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;

    // Check if all files in the spec are installed
    for (final file in spec.files) {
      if (!await repository.isInstalled(file.filename)) {
        return false;
      }
    }

    return true;
  }

  @override
  Stream<DownloadProgress> downloadModelWithProgress(
    ModelSpec spec, {
    String? token,
  }) async* {
    await _ensureInitialized();

    edgeAiLog('WebModelManager: Starting download for ${spec.name}');

    // Before any byte: a file a newer version of the app installed stays.
    await refuseForeignRecords(spec.files);

    // Fileless identity installs — ONNX web (Transformers.js resolves + caches
    // the HF repo from the repo id in `spec.modelSource`, see
    // flutter_edge_ai_onnx's `TransformersWebResolver`) and builtIn (the
    // OS/browser owns the weights, e.g. Gemini Nano via the Chrome Prompt API).
    // Core must not byte-download either — otherwise a builtIn spec falls into
    // the per-file handler loop below and the bundled handler tries to fetch a
    // nonexistent `/<name>` resource. Skip the loop; just publish the identity
    // as active. Mirrors the fileless-restore branch above.
    if (spec is InferenceModelSpec &&
        (spec.fileType == ModelFileType.onnx ||
            spec.fileType == ModelFileType.builtIn)) {
      await _activateModel(spec);
      yield const DownloadProgress(
        currentFileIndex: 1,
        totalFiles: 1,
        currentFileProgress: 100,
        currentFileName: 'Complete',
      );
      edgeAiLog(
        'WebModelManager: fileless (web) model set as active: ${spec.name}',
      );
      return;
    }

    // Phase 5: Delegate to Modern API
    final registry = ServiceRegistry.instance;
    final handlerRegistry = registry.sourceHandlerRegistry;
    final totalFiles = spec.files.length;

    for (int i = 0; i < totalFiles; i++) {
      final file = spec.files[i];

      // Emit file start progress
      yield DownloadProgress(
        currentFileIndex: i,
        totalFiles: totalFiles,
        currentFileProgress: 0,
        currentFileName: file.filename,
      );

      // Get handler for this file's source
      final handler = handlerRegistry.getHandler(file.source);
      if (handler == null) {
        throw ModelStorageException(
          'No handler for ${file.source.runtimeType}',
          null,
          'downloadModelWithProgress',
        );
      }

      // For NetworkSource with token, update the source
      ModelSource sourceToInstall = file.source;
      if (sourceToInstall is NetworkSource && token != null) {
        sourceToInstall = NetworkSource(sourceToInstall.url, authToken: token);
      }

      // Download via Modern API handler with progress
      // All handlers implement installWithProgress (handlers that don't support
      // true progress will emit 100% immediately)
      await for (final progress in handler.installWithProgress(
        sourceToInstall,
        modelType: _toRepoType(spec.type),
      )) {
        yield DownloadProgress(
          currentFileIndex: i,
          totalFiles: totalFiles,
          currentFileProgress: progress,
          currentFileName: file.filename,
        );
      }
    }

    // Set as active after successful download
    await _activateModel(spec);

    // Emit final progress
    yield DownloadProgress(
      currentFileIndex: totalFiles,
      totalFiles: totalFiles,
      currentFileProgress: 100,
      currentFileName: 'Complete',
    );

    edgeAiLog('WebModelManager: Download completed for ${spec.name}');
  }

  @override
  Future<void> downloadModel(ModelSpec spec, {String? token}) async {
    await _ensureInitialized();
    // Use the stream version but don't yield progress
    await for (final _ in downloadModelWithProgress(spec, token: token)) {
      // Just consume the stream
    }
  }

  /// Deletes a model: for each file, the bytes the browser stores for it
  /// (kept while another installed file or active model still reads them),
  /// then its record, so a failure leaves the uninstall retryable.
  @override
  Future<void> deleteModel(ModelSpec spec) async {
    await _ensureInitialized();
    final removalId = await _removalIdOf(spec);

    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;
    final fileSystem = registry.fileSystemService as WebFileSystemService;
    final removing = {for (final file in spec.files) file.filename};
    // The caller closed the model built from [spec] and clears its identity
    // after this; the active models of the other roles still read their
    // files. This role's is told apart by role, not identity (a restored
    // spec is another object), and fileless models (built-in OS models,
    // ONNX web text generation) read no stored file: their spec's name is a
    // carrier.
    final readers = activeModelsOf(
      this,
    ).where((m) => m.type != spec.type && !readsNoFile(m));
    final read = {
      for (final model in readers)
        for (final file in model.files) file.filename,
    };

    try {
      await _deleteFiles(spec, removing, readers, read, repository, fileSystem);
    } catch (e) {
      // A removal that stopped halfway: each record deletion already let its
      // manifests go. The removal's own error is the one reported.
      try {
        await (await _startedInstallStorage())?.recordRemoved(null, spec);
      } catch (bookkeeping) {
        edgeAiLog('[InstallStorage] after a failed delete: $bookkeeping');
      }
      rethrow;
    }
    await (await _startedInstallStorage())?.recordRemoved(removalId, spec);
    await _verifyInstallStorage('deleteModel ${spec.name}', removing: spec);
    edgeAiLog('WebModelManager: Model ${spec.name} deleted');
  }

  Future<void> _deleteFiles(
    ModelSpec spec,
    Set<String> removing,
    Iterable<ModelSpec> readers,
    Set<String> read,
    repo.ModelRepository repository,
    WebFileSystemService fileSystem,
  ) async {
    for (final file in spec.files) {
      // Freed from the spec's own source, its cache key: another record of
      // that key may be gone already, its uninstallModel having kept these
      // bytes for this model (a file of the same name another role reads is
      // refused there, so only a shared cache key gets here that way).
      await deleteWebStoredBytes(
        file.filename,
        file.source,
        removing: removing,
        readers: readers,
      );
      // A file another active model reads keeps its URL and its record:
      // that model's own uninstall frees them, and its bytes, later.
      if (read.contains(file.filename)) continue;
      fileSystem.unregisterUrl(file.filename);
      await repository.deleteModel(file.filename);
    }
  }

  repo.ModelType _toRepoType(ModelManagementType type) => switch (type) {
    ModelManagementType.inference => repo.ModelType.inference,
    ModelManagementType.embedding => repo.ModelType.embedding,
    ModelManagementType.stt => repo.ModelType.stt,
    ModelManagementType.tts => repo.ModelType.tts,
  };

  /// Gets list of installed model filenames
  ///
  /// Phase 5.5: Delegates to Modern API (ModelRepository) instead of
  /// querying _installedModels map.
  @override
  Future<List<String>> getInstalledModels(ModelManagementType type) async {
    await _ensureInitialized();

    // Phase 5: Delegate to Modern API
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;

    // Get all installed models from repository
    final allInstalled = await repository.listInstalled();

    final filtered = allInstalled
        .where((m) => m.type == _toRepoType(type))
        .toList();

    // Return filenames
    return filtered.map((m) => m.id).toList();
  }

  /// Checks if any model is installed
  ///
  /// Phase 5.5: Delegates to Modern API (ModelRepository) instead of
  /// checking _installedModels map.
  @override
  Future<bool> isAnyModelInstalled(ModelManagementType type) async {
    await _ensureInitialized();

    // Phase 5: Delegate to Modern API
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;

    // Get all installed models from repository
    final allInstalled = await repository.listInstalled();

    return allInstalled.any((m) => m.type == _toRepoType(type));
  }

  @override
  Future<void> performCleanup() async {
    await _ensureInitialized();
    edgeAiLog('WebModelManager: Cleanup not needed on web');
  }

  /// Validates if a model is properly installed
  ///
  /// Phase 5.3: Delegates to Modern API (isModelInstalled) instead of
  /// checking manual _installedModels map.
  @override
  Future<bool> validateModel(ModelSpec spec) async {
    await _ensureInitialized();

    // Phase 5: Delegate to Modern API
    // validateModel is essentially the same as isModelInstalled on web
    return await isModelInstalled(spec);
  }

  @override
  Future<Map<String, String>?> getModelFilePaths(ModelSpec spec) async {
    await _ensureInitialized();

    // Phase 5: Delegate to Modern API
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;
    final fileSystem = registry.fileSystemService as WebFileSystemService;

    // Check installation via repository
    bool allFilesInstalled = true;
    for (final file in spec.files) {
      if (!await repository.isInstalled(file.filename)) {
        allFilesInstalled = false;
        break;
      }
    }

    if (!allFilesInstalled) {
      return null;
    }

    final filePaths = <String, String>{};

    for (final file in spec.files) {
      // Get URL from WebFileSystemService based on source type
      final String path;

      if (file.source is NetworkSource) {
        // Web: Get registered URL (blob URL for auth downloads)
        // If URL lost (page reload), restore from Cache API
        var url = fileSystem.getUrl(file.filename);
        if (url == null) {
          edgeAiLog(
            '[WebModelManager] Blob URL lost for ${file.filename}, restoring from cache...',
          );

          // Try to restore from Cache API
          final networkSource = file.source as NetworkSource;
          final downloadService =
              registry.downloadService as WebDownloadService;
          final cacheService = downloadService.cacheService;

          // Get cached blob URL (cache service handles URL normalization internally)
          final cachedBlobUrl = await cacheService.getCachedBlobUrl(
            networkSource.url,
          );
          if (cachedBlobUrl != null) {
            edgeAiLog(
              '[WebModelManager] ✅ Restored blob URL from cache: $cachedBlobUrl',
            );
            // Re-register the blob URL
            fileSystem.registerUrl(file.filename, cachedBlobUrl);
            url = cachedBlobUrl;
          } else {
            edgeAiLog(
              '[WebModelManager] ⚠️  Not found in cache, will use original URL (may require auth)',
            );
          }
        }
        path = url ?? (file.source as NetworkSource).url;
      } else if (file.source is BundledSource) {
        // Web: Bundled resources
        path = await fileSystem.getBundledResourcePath(
          (file.source as BundledSource).resourceName,
        );
      } else if (file.source is AssetSource) {
        // Web: Get registered Blob URL (created by WebAssetSourceHandler)
        // If URL lost (page reload), recreate it
        var url = fileSystem.getUrl(file.filename);
        if (url == null) {
          edgeAiLog(
            '[WebModelManager] Blob URL lost for ${file.filename}, recreating from asset...',
          );
          // Recreate Blob URL by reinstalling
          final handler = registry.sourceHandlerRegistry.getHandler(
            file.source,
          );
          if (handler != null) {
            await handler.install(
              file.source,
              modelType: _toRepoType(spec.type),
            );
            url = fileSystem.getUrl(file.filename);
          }
        }
        path = url ?? (file.source as AssetSource).normalizedPath;
      } else if (file.source is FileSource) {
        // Web: External URL or registered path
        final fileSource = file.source as FileSource;
        path = fileSystem.getUrl(file.filename) ?? fileSource.path;
      } else {
        // Fallback: the managed read path
        path = await fileSystem.getReadTargetPath(file.filename);
      }

      filePaths[file.prefsKey] = path;
    }

    return filePaths.isNotEmpty ? filePaths : null;
  }

  /// Gets storage statistics for installed models
  ///
  /// Phase 5.3: Delegates to Modern API (ModelRepository) instead of
  /// checking manual _installedModels map.
  @override
  Future<Map<String, int>> getStorageStats() async {
    await _ensureInitialized();

    // Phase 5: Delegate to Modern API
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;

    // Get all installed models from repository
    final allInstalled = await repository.listInstalled();
    final installedCount = allInstalled.length;

    // Count by type
    final inferenceCount = allInstalled
        .where((m) => m.type == repo.ModelType.inference)
        .length;
    final embeddingCount = allInstalled
        .where((m) => m.type == repo.ModelType.embedding)
        .length;

    return {
      'protectedFiles': installedCount,
      'totalSizeBytes': 0, // Unknown for web URLs (no local file system)
      'totalSizeMB': 0,
      'inferenceModels': inferenceCount,
      'embeddingModels': embeddingCount,
    };
  }

  /// Modern API: Ensures a model spec is ready for use
  ///
  /// Phase 5.1: This method now delegates to ServiceRegistry (Modern API)
  /// instead of manually managing state. All installation is handled by
  /// source handlers through the ServiceRegistry pattern.
  @override
  Future<void> ensureModelReadyFromSpec(ModelSpec spec) async {
    await _ensureInitialized();

    if (spec is InferenceModelSpec &&
        (spec.fileType == ModelFileType.onnx ||
            spec.fileType == ModelFileType.builtIn)) {
      await _activateModel(spec);
      return;
    }

    // Before any request: a file a newer version of the app installed is
    // not this release's to download over (isInstalled is false for it).
    // The fileless specs above read no stored file; their name is a carrier.
    await refuseForeignRecords(spec.files);

    // Phase 5: Delegate to ServiceRegistry (Modern API)
    final registry = ServiceRegistry.instance;
    final handlerRegistry = registry.sourceHandlerRegistry;
    final repository = registry.modelRepository;

    // Check if already installed via repository
    bool allFilesInstalled = true;
    for (final file in spec.files) {
      if (!await repository.isInstalled(file.filename)) {
        allFilesInstalled = false;
        break;
      }
    }

    if (!allFilesInstalled) {
      // Install via Modern API handlers
      for (final file in spec.files) {
        final handler = handlerRegistry.getHandler(file.source);
        if (handler == null) {
          throw ModelStorageException(
            'No handler for ${file.source.runtimeType}',
            null,
            'ensureModelReadyFromSpec',
          );
        }
        await handler.install(file.source, modelType: _toRepoType(spec.type));
      }
    }

    await _activateModel(spec);
  }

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

  // Active models (modern API)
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

  /// Clears model cache (legacy method)
  ///
  /// ⚠️ Note: In Modern API, model persistence is managed by ModelRepository.
  /// This method only clears active model references, not installed models.
  /// Use deleteModel() to remove installed models.
  @override
  Future<void> clearModelCache() async {
    await _ensureInitialized();

    // Clear active models
    _activeInferenceModel = null;
    _activeEmbeddingModel = null;

    edgeAiLog('WebModelManager: Model cache cleared (active models reset)');
  }

  @override
  Future<void> clearActiveInferenceIdentity() async {
    await _ensureInitialized();
    try {
      await _activeIdentities.clear(ActiveIdentityKind.inference);
      _activeInferenceModel = null;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveInferenceIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active inference identity cleared');
    await _verifyInstallStorage('clearActiveInferenceIdentity');
  }

  @override
  Future<void> clearActiveEmbeddingIdentity() async {
    try {
      final mutation = _activeEmbeddingIdentityCoordinator.enqueueOrThrow(
        const ActiveEmbeddingIdentityRecord.cleared(),
      );
      await mutation.committed;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveEmbeddingIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active embedding identity cleared');
    await _verifyInstallStorage('clearActiveEmbeddingIdentity');
  }

  @override
  Future<void> clearActiveSttIdentity() async {
    await _ensureInitialized();
    try {
      await _activeIdentities.clear(ActiveIdentityKind.stt);
      _activeSttModel = null;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveSttIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active STT identity cleared');
    await _verifyInstallStorage('clearActiveSttIdentity');
  }

  @override
  Future<void> clearActiveTtsIdentity() async {
    // TTS is native-only; web keeps only the in-memory reference (no prefs).
    _activeTtsModel = null;
    edgeAiLog('WebModelManager: active TTS identity cleared (in-memory only)');
    await _verifyInstallStorage('clearActiveTtsIdentity');
  }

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
      // TTS is native-only; on web we keep the in-memory reference so the API
      // doesn't throw, but do not persist/restore (its backend is a stub).
      _activeTtsModel = spec;
      edgeAiLog('✅ Set active TTS model (web, in-memory only): ${spec.name}');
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
      edgeAiLog('[WebModelManager] persistActiveInferenceIdentity failed: $e');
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
      edgeAiLog('[WebModelManager] persistActiveSttIdentity failed: $e');
      Error.throwWithStackTrace(e, stackTrace);
    }
  }

  // === Storage Management Implementation ===

  @override
  Future<StorageStats> getStorageInfo() async {
    await _ensureInitialized();
    // Web platform doesn't have file system access, return empty stats
    return const StorageStats(
      totalFiles: 0,
      totalSizeBytes: 0,
      orphanedFiles: [],
    );
  }

  @override
  Future<List<OrphanedFileInfo>> getOrphanedFiles() async {
    await _ensureInitialized();
    // Web platform doesn't have file system access, no orphaned files
    return [];
  }

  @override
  Future<int> cleanupStorage() async {
    await _ensureInitialized();
    // Web platform doesn't have file system access, nothing to cleanup
    edgeAiLog('WebModelManager: cleanupStorage() is a no-op on web');
    return 0;
  }

  // === Web Cache Management (NEW) ===

  /// Clear browser cache for models
  ///
  /// Deletes all cached model data from browser Cache API.
  /// deleteModel() deletes one model's entries; this deletes every entry,
  /// installed models' included.
  Future<void> clearCache() async {
    await _ensureInitialized();

    try {
      final registry = ServiceRegistry.instance;
      final downloadService = registry.downloadService as WebDownloadService;
      await downloadService.cacheService.clearCache();
      edgeAiLog('WebModelManager: Browser cache cleared');
    } catch (e) {
      edgeAiLog('WebModelManager: clearCache failed: $e');
      rethrow;
    }
  }

  /// Get cache statistics
  ///
  /// Returns information about browser cache usage.
  Future<Map<String, dynamic>> getCacheStats() async {
    await _ensureInitialized();

    try {
      final registry = ServiceRegistry.instance;
      final downloadService = registry.downloadService as WebDownloadService;
      final cacheService = downloadService.cacheService;

      final quota = await cacheService.getStorageQuota();
      final urls = await cacheService.getCachedUrls();

      return {
        'cachedUrls': urls.length,
        'storageUsage': quota.usage,
        'storageQuota': quota.quota,
        'usagePercent': quota.usagePercent,
        'availableBytes': quota.available,
      };
    } catch (e) {
      edgeAiLog('[WebModelManager] ❌ getCacheStats failed: $e');
      return {
        'cachedUrls': 0,
        'storageUsage': 0,
        'storageQuota': 0,
        'usagePercent': 0.0,
        'availableBytes': 0,
      };
    }
  }
}
