import 'package:flutter_edge_ai/src/model_management/forgets_initialization.dart';
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart';
import 'package:flutter_edge_ai/src/model_management/active_image_gen_identity.dart';
import 'package:flutter_edge_ai/src/model_management/image_gen_slot.dart';
import 'package:flutter_edge_ai/src/lifecycle/activation_step.dart';
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/handlers/web_network_source_handler.dart'
    show webDownloadToken;
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/load_file_paths.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/model_activation.dart';
import 'package:flutter_edge_ai/src/model_management/restored_filename.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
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
    implements
        LoadsModelFilePaths,
        DecisionSlot,
        ImageGenSlot,
        InstalledModelActivation,
        ActiveEmbeddingIdentityObserver,
        ForgetsInitialization {
  WebModelManager({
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
  /// initialization; a restore failure degrades to "no active model" rather
  /// than throwing, so a corrupt/unreadable prefs state never blocks app
  /// startup (#314 follow-up). The cached future always completes normally.
  Future<void>? _initFuture;

  /// Initializes the web model manager. Idempotent and concurrency-safe.
  Future<void> initialize() => _initFuture ??= _doInit();

  @override
  void forgetInitialization() => _initFuture = null;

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
        edgeAiLog('WebModelManager: $kind restore failed at\n$st');
      }
    }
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
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(
      prefs,
      ActiveIdentityKind.inference,
    );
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
  Future<String> _migrateLegacyCompanionForRestore({
    required String modelId,
    required String persistedFilename,
    required ModelSource source,
    required repo.ModelType repoType,
    required String prefsKey,
  }) async {
    final namespaced = FileNameUtils.namespaced(modelId, persistedFilename);
    if (namespaced == persistedFilename) return persistedFilename;

    final repository = ServiceRegistry.instance.modelRepository;
    // A newer version of the app holds either name: migrate nothing, write no
    // record over it (isInstalled is false for its record, which a migration
    // would otherwise read as a free name).
    if (await repository.isUnknownRecord(persistedFilename) ||
        await repository.isUnknownRecord(namespaced)) {
      return persistedFilename;
    }
    final plainInstalled = await repository.isInstalled(persistedFilename);
    final namespacedInstalled = await repository.isInstalled(namespaced);
    if (!plainInstalled && !namespacedInstalled) {
      return persistedFilename; // nothing on record to migrate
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
          // The bytes stay where the plain name's install stored them. That
          // record is a release's from before the namespacing, which wrote no
          // location, so this is null unless that release's plain name
          // collided with a later install's record.
          webLocation: (await repository.loadModel(persistedFilename))
              ?.webLocation,
        ),
      );
      edgeAiLog(
        '[WebModelManager] migrated legacy companion "$persistedFilename" -> '
        '"$namespaced" (install-identity-namespacing)',
      );
    }
    if (plainInstalled) await repository.deleteModel(persistedFilename);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefsKey, namespaced);
    return namespaced;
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
    final effectiveTokenizerFilename = tokenizerFilenameExplicit
        ? tokenizerFilename
        : await _migrateLegacyCompanionForRestore(
            modelId: FileNameUtils.getBaseName(modelFilename),
            persistedFilename: tokenizerFilename,
            source: tokenizerSource,
            repoType: repo.ModelType.embedding,
            prefsKey: PreferencesKeys.activeEmbeddingTokenizerFilename,
          );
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
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(prefs, ActiveIdentityKind.stt);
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
    final effectiveTokenizerFilename = await _migrateLegacyCompanionForRestore(
      modelId: FileNameUtils.getBaseName(modelFilename),
      persistedFilename: tokenizerFilename,
      source: tokenizerSource,
      repoType: repo.ModelType.stt,
      prefsKey: PreferencesKeys.activeSttTokenizerFilename,
    );

    final repository = ServiceRegistry.instance.modelRepository;
    // Dart 3.13.1 dart2wasm misreads `!await a || ...`: test/web/dart2wasm_await_test.dart.
    final modelInstalled = await repository.isInstalled(modelFilename);
    final tokenizerInstalled = await repository.isInstalled(
      effectiveTokenizerFilename,
    );
    if (!modelInstalled || !tokenizerInstalled) {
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

  /// Mirror of [_restoreActiveSttModel] for the decision role's one file.
  Future<void> _restoreActiveDecisionModel() async {
    final prefs = await SharedPreferences.getInstance();
    final identity = ActiveIdentityStore.read(
      prefs,
      ActiveIdentityKind.decision,
    );
    final name = identity?[PreferencesKeys.activeDecisionName];
    final filename = identity?[PreferencesKeys.activeDecisionFilename];
    final source = ModelSource.tryDecode(
      identity?[PreferencesKeys.activeDecisionSource],
    );
    if (name == null || filename == null) return;
    if (source == null) {
      restoreNotice(
        '[WebModelManager] active decision restore: malformed source — '
        'skipping',
      );
      return;
    }
    final installed = await ServiceRegistry.instance.modelRepository
        .isInstalled(filename);
    if (!installed) {
      _restoreSkipped(
        '[WebModelManager] active decision restore: file missing — skipping',
      );
      return;
    }
    _activeDecisionModel = DecisionModelSpec(
      name: name,
      files: [DecisionModelFile(source: source, filename: filename)],
      variantId: identity?[PreferencesKeys.activeDecisionVariantId],
      catalogName: identity?[PreferencesKeys.activeDecisionCatalogName],
    );
    edgeAiLog('[WebModelManager] restored active decision model: $name');
  }

  /// Mirror of [_restoreActiveDecisionModel] for the imageGen role: every
  /// recorded file must still be installed.
  Future<void> _restoreActiveImageGenModel() async {
    final prefs = await SharedPreferences.getInstance();
    final (:record, :rejection) = ActiveImageGenIdentityRecord.decode(
      prefs.getString(PreferencesKeys.activeImageGenIdentityRecord),
    );
    if (rejection != null) {
      restoreNotice(
        '[WebModelManager] active image generator restore: its record is '
        'refused, because $rejection — skipping',
      );
      return;
    }
    if (record == null) return;
    final repository = ServiceRegistry.instance.modelRepository;
    for (final f in record.files) {
      if (!await repository.isInstalled(f.filename)) {
        _restoreSkipped(
          '[WebModelManager] active image generator restore: ${f.filename} '
          'missing — skipping',
        );
        return;
      }
    }
    if (record.files.isEmpty) {
      restoreNotice(
        '[WebModelManager] active image generator restore: it names an '
        'installation, which the web does not hold — skipping',
      );
      return;
    }
    _activeImageGenModel = ImageGenModelSpec(
      name: record.name,
      files: [
        for (final f in record.files)
          ImageGenModelFile(
            source: f.source,
            filename: f.filename,
            role: f.role,
          ),
      ],
      variantId: record.variantId,
      catalogName: record.catalogName,
    );
    edgeAiLog(
      '[WebModelManager] restored active image generator: ${record.name}',
    );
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
    final readers = activeModelsOf(this)
        .where((m) => m.type != spec.type && !readsNoFile(m));
    final read = {
      for (final model in readers)
        for (final file in model.files) file.filename,
    };

    for (final file in spec.files) {
      // What the file's record says it stored (B124), else what the spec's
      // own source stored: another record of a shared cache key may be gone
      // already, its uninstallModel having kept these bytes for this model
      // (a file of the same name another role reads is refused there, so
      // only a shared cache key gets here that way).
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

    edgeAiLog('WebModelManager: Model ${spec.name} deleted');
  }

  repo.ModelType _toRepoType(ModelManagementType type) => switch (type) {
    ModelManagementType.inference => repo.ModelType.inference,
    ModelManagementType.embedding => repo.ModelType.embedding,
    ModelManagementType.stt => repo.ModelType.stt,
    ModelManagementType.decision => repo.ModelType.decision,
    ModelManagementType.custom => repo.ModelType.custom,
    ModelManagementType.imageGen => repo.ModelType.imageGen,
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

  /// The paths of [spec]'s files as this page has them, never downloading:
  /// a network file whose stored copy this page cannot find is named by its
  /// URL, which an uninstall, a lease or a look at the paths only compares.
  /// A load hands its engine [loadModelFilePaths] instead.
  @override
  Future<Map<String, String>?> getModelFilePaths(ModelSpec spec) =>
      _modelFilePaths(spec, load: false);

  /// What a load hands [spec]'s engine: as [getModelFilePaths], but a
  /// network file whose stored copy is gone is downloaded again
  /// ([_downloadAgain]), never handed out as its URL.
  @override
  Future<Map<String, String>?> loadModelFilePaths(ModelSpec spec) =>
      _modelFilePaths(spec, load: true);

  Future<Map<String, String>?> _modelFilePaths(
    ModelSpec spec, {
    required bool load,
  }) async {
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
        final networkSource = file.source as NetworkSource;
        final downloadService = registry.downloadService as WebDownloadService;
        // The URL registered by this page, else the stored copy (after a
        // reload), else, for a load only, a new copy.
        path =
            fileSystem.getUrl(file.filename) ??
            await _storedCopyUrl(
              file.filename,
              networkSource,
              downloadService,
              repository,
              fileSystem,
            ) ??
            (load
                ? await _downloadAgain(
                    file.filename,
                    networkSource,
                    downloadService,
                    repository,
                  )
                : networkSource.url);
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

  /// The URL of [filename]'s stored copy, registered for it, when this page
  /// still has one: on a [WebStorageMode.streaming] page, the whole OPFS
  /// file its record names ([opfsFileIsWhole]), as `opfs://`, with no
  /// download, lock or warning; for any other record the Cache API entry of
  /// [source]'s URL, as a `blob:` URL. Null when there is none, and for an
  /// OPFS record on a cacheApi or none page, which has no OPFS service
  /// ([opfsFileSizeOf]): its load is then refused as stored elsewhere
  /// ([_downloadAgain]), and for a record of another source URL. A read of
  /// the OPFS file that fails other than as not found throws, on every
  /// caller, an uninstall and a lease included: a file it cannot tell is
  /// whole is neither handed out nor taken as gone.
  Future<String?> _storedCopyUrl(
    String filename,
    NetworkSource source,
    WebDownloadService downloadService,
    repo.ModelRepository repository,
    WebFileSystemService fileSystem,
  ) async {
    final record = await repository.loadModel(filename);
    // The bytes of another source under the name are not this spec's
    // ([_downloadAgain] refuses them by name).
    if (record != null && !webRecordIsOf(record, source.url)) return null;
    if (WebLocation.tryParse(record?.webLocation ?? '') case WebOpfsLocation(
      :final name,
    )) {
      if (!opfsFileIsWhole(await opfsFileSizeOf(name), record!.sizeBytes)) {
        return null;
      }
      final url = 'opfs://$name';
      fileSystem.registerUrl(filename, url);
      return url;
    }
    final cached = await downloadService.cacheService.getCachedBlobUrl(
      source.url,
    );
    if (cached != null) fileSystem.registerUrl(filename, cached);
    return cached;
  }

  /// Stores the bytes of an installed network model again, as its install
  /// did, and returns the URL registered for [filename]: what a load hands
  /// the engine when the page no longer has them (a cache entry the browser
  /// evicted or could not read, an OPFS file that is gone or not whole).
  /// The download goes where the record says the bytes are, with the token
  /// the install would send when it is the one passed to `initialize` (a
  /// token given to the install itself is not stored with the record).
  /// Never the bare network URL: a gated model would fail inside the
  /// engine, a public one would be read from the network on every load.
  ///
  /// What [_storedCopyUrl] found is decided again under the location's
  /// store lock, the record read again with the preferences reloaded
  /// ([currentWebRecord]): an OPFS file another tab stored whole meanwhile
  /// is registered as it is, with no download.
  ///
  /// Throws a [StateError] naming the file, and leaves no new copy:
  /// - for a record of another source URL than [source] (another tab, or
  ///   this one, installed the name again): nothing is downloaded;
  /// - for a record whose bytes this page would store elsewhere (the storage
  ///   mode changed, or a release that wrote no location installed it);
  /// - for a record uninstalled or installed again before the lock was
  ///   taken; nothing is deleted;
  /// - for an OPFS file not whole that cannot be deleted; nothing is
  ///   downloaded;
  /// - for a download that fails (an OPFS file it began is deleted), and
  ///   for a downloaded file whose size cannot be read (it is deleted, and
  ///   its URL unregistered);
  /// - when the record was uninstalled or replaced meanwhile, in this tab or
  ///   another ([keepRestoredWebBytes]): the copy is dropped, and its bytes
  ///   freed unless a record names them ([freeUnownedWebBytes]).
  Future<String> _downloadAgain(
    String filename,
    NetworkSource source,
    WebDownloadService downloadService,
    repo.ModelRepository repository,
  ) async {
    final record = await repository.loadModel(filename);
    final recorded = record?.webLocation;
    final location = downloadService.locationOf(source.url, filename);
    if (record == null) {
      throw StateError(
        '$filename is not installed any more. Install it again.',
      );
    }
    if (!webRecordIsOf(record, source.url)) {
      throw StateError(
        '$filename is installed from ${webRecordSourceOf(record)}, not '
        '${webUrlForMessage(source.url)}; nothing was downloaded. Install '
        'the model again.',
      );
    }
    if (recorded != location) {
      throw StateError(
        'The stored copy of $filename could not be read, and this page '
        'stores downloads elsewhere ($location, the record says $recorded). '
        'Install the model again.',
      );
    }
    final fileSystem =
        ServiceRegistry.instance.fileSystemService as WebFileSystemService;
    final hold = await holdStoreLocation(location, filename);
    try {
      // What was decided above read this tab's copy of the record, before
      // the lock: another tab may have installed the name again or stored
      // the file whole meanwhile. Decided again here, so its file is never
      // deleted.
      final current = await currentWebRecord(filename);
      if (current == null) {
        throw StateError(
          '$filename was uninstalled before its stored copy was downloaded '
          'again; nothing was changed. Install it again.',
        );
      }
      // The same URL as [record], which is [source]'s.
      if (!webRecordStands(record, current, location)) {
        throw StateError(
          '$filename was uninstalled or installed again before its stored '
          'copy was downloaded again; nothing was changed. Load the model '
          'again.',
        );
      }
      if (WebLocation.tryParse(location) case WebOpfsLocation(:final name)
          when opfsFileIsWhole(await opfsFileSizeOf(name), current.sizeBytes)) {
        final url = 'opfs://$name';
        fileSystem.registerUrl(filename, url);
        return url;
      }
      // An OPFS file left there is not whole, and the download would take
      // it as stored: a file that cannot be deleted fails the load.
      await dropUnfinishedWebBytes(location);
      warnInRelease(
        'the stored copy of $filename could not be read; downloading it '
        'again.',
      );
      try {
        await downloadService
            .downloadWithProgress(
              source.url,
              filename,
              token: webDownloadToken(
                source,
                ServiceRegistry.instance.huggingFaceToken,
              ),
            )
            .drain<void>();
      } catch (e, stack) {
        var left = '';
        try {
          await dropUnfinishedWebBytes(location);
        } catch (dropped) {
          left = ' $dropped';
        }
        Error.throwWithStackTrace(
          StateError(
            'The stored copy of $filename could not be read, and downloading '
            'it again failed: $e.$left Install the model again if it needs a '
            'token of its own.',
          ),
          stack,
        );
      }
      final url =
          fileSystem.getUrl(filename) ??
          (throw StateError(
            '$filename was downloaded again but not registered.',
          ));
      final bool kept;
      try {
        kept = await keepRestoredWebBytes(current, location);
      } catch (e, stack) {
        // The size could not be read: the copy is not handed out, and a
        // load downloads it again.
        await dropUnrecordedWebBytes(filename, location, e, stack);
      }
      if (!kept) {
        fileSystem.unregisterUrl(filename);
        await freeUnownedWebBytes(location);
        throw StateError(
          '$filename was uninstalled or installed again while its stored copy '
          'was downloaded again; the copy was dropped. Load the model again.',
        );
      }
      return url;
    } finally {
      await hold?.release();
    }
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

  // Active models (modern API)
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
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.inference);
      _activeInferenceModel = null;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveInferenceIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active inference identity cleared');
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
  }

  @override
  Future<void> clearActiveSttIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.stt);
      _activeSttModel = null;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveSttIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active STT identity cleared');
  }

  @override
  Future<void> clearActiveDecisionIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.clear(prefs, ActiveIdentityKind.decision);
      _activeDecisionModel = null;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveDecisionIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active decision identity cleared');
  }

  @override
  Future<void> clearActiveImageGenIdentity() async {
    await _ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(PreferencesKeys.activeImageGenIdentityRecord);
      _activeImageGenModel = null;
    } catch (e) {
      edgeAiLog('[WebModelManager] clearActiveImageGenIdentity failed: $e');
      rethrow;
    }
    edgeAiLog('WebModelManager: active image generation identity cleared');
  }

  @override
  Future<void> clearActiveTtsIdentity() async {
    // TTS is native-only; web keeps only the in-memory reference (no prefs).
    _activeTtsModel = null;
    edgeAiLog('WebModelManager: active TTS identity cleared (in-memory only)');
  }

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
    } else if (spec is DecisionModelSpec) {
      final file = spec.files.single;
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.decision, {
        PreferencesKeys.activeDecisionName: spec.name,
        PreferencesKeys.activeDecisionFilename: file.filename,
        PreferencesKeys.activeDecisionSource: file.source.encode(),
        PreferencesKeys.activeDecisionVariantId: ?spec.variantId,
        PreferencesKeys.activeDecisionCatalogName: ?spec.catalogName,
      });
      _activeDecisionModel = spec;
      edgeAiLog('✅ Set active decision model: ${spec.name}');
    } else if (spec is ImageGenModelSpec) {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(
        PreferencesKeys.activeImageGenIdentityRecord,
        ActiveImageGenIdentityRecord.fromSpec(spec).encode(),
      )) {
        throw StateError('the active image generator was not stored');
      }
      _activeImageGenModel = spec;
      edgeAiLog('✅ Set active image generator: ${spec.name}');
    } else if (spec is TtsModelSpec) {
      // TTS is native-only; on web we keep the in-memory reference so the API
      // doesn't throw, but do not persist/restore (its backend is a stub).
      _activeTtsModel = spec;
      edgeAiLog('✅ Set active TTS model (web, in-memory only): ${spec.name}');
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
      final filename = spec.files
          .firstWhere(
            (f) => f.prefsKey == PreferencesKeys.installedModelFileName,
          )
          .filename;
      final lora = spec.files
          .where((f) => f.prefsKey == PreferencesKeys.installedLoraFileName)
          .firstOrNull;
      final prefs = await SharedPreferences.getInstance();
      // One setString, so no reader can see half of it (#468: readers on any
      // manager instance share one preferences cache) and no crash can leave
      // one model's filename next to another's type.
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.inference, {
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
      final modelFile = spec.files.firstWhere(
        (f) => f.prefsKey == PreferencesKeys.sttModelFile,
      );
      final tokenizerFile = spec.files.firstWhere(
        (f) => f.prefsKey == PreferencesKeys.sttTokenizerFile,
      );
      final prefs = await SharedPreferences.getInstance();
      // One setString — see _persistActiveInferenceIdentity.
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.stt, {
        PreferencesKeys.activeSttFilename: modelFile.filename,
        PreferencesKeys.activeSttTokenizerFilename: tokenizerFile.filename,
        PreferencesKeys.activeSttModelType: spec.sttModelType.name,
        PreferencesKeys.activeSttSource: spec.modelSource.encode(),
        PreferencesKeys.activeSttTokenizerSource: spec.tokenizerSource.encode(),
      });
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
