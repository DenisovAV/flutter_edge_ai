import 'package:flutter_edge_ai/src/api/speech_hugging_face.dart'
    show huggingFaceRepoOf, resolveSpeechRepo, sayResolvedVariant;
import 'package:flutter_edge_ai/src/api/bundle_progress.dart';
import 'package:flutter_edge_ai/src/api/installations.dart'
    show installationIdOfResult, withInstallationId;
import 'package:flutter_edge_ai/src/api/install_expectations.dart';
import 'package:flutter_edge_ai/src/api/v2_route.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

/// Fluent builder for STT (speech-to-text) model installation
///
/// Provides type-safe API for installing STT models (requires model + tokenizer).
/// Automatically sets the installed model as the active STT model.
///
/// The model is SELECTABLE like inference models: [ofType] is required so the
/// installed [SttModelSpec] carries an [SttModelType] (mirrors
/// [InferenceModelSpec.modelType]) — a single generic backend can then dispatch
/// to the right runtime profile instead of hardcoding one model.
///
/// Usage:
/// ```dart
/// await FlutterEdgeAi.installStt()
///   .modelFromNetwork('https://example.com/model.tflite', token: 'hf_...')
///   .tokenizerFromNetwork('https://example.com/tokenizer.json', token: 'hf_...')
///   .ofType(SttModelType.moonshine)
///   .withModelProgress((p) => print('Model: $p%'))
///   .withTokenizerProgress((p) => print('Tokenizer: $p%'))
///   .install();
/// ```
class SttInstallationBuilder {
  ModelSource? _modelSource;
  ModelSource? _tokenizerSource;
  SttModelType? _sttModelType;
  void Function(int progress)? _onModelProgress;
  void Function(int progress)? _onTokenizerProgress;
  void Function(int progress)? _onProgress;
  CancelToken? _cancelToken;

  /// What each network file must be once installed.
  FileExpectation _modelExpected = const FileExpectation();
  FileExpectation _tokenizerExpected = const FileExpectation();

  /// The catalog variant this builder installs ([fromCatalog]).
  SttVariant? _catalogVariant;

  /// The Hugging Face repo [install] resolves ([fromHuggingFace]), and the
  /// token for it.
  String? _hfRepo;
  String? _hfToken;

  /// Installs the speech recognizer of the Hugging Face repo [repo]
  /// (`org/name`, or its `https://huggingface.co/org/name` URL), resolved
  /// when [install] runs by a resolver an STT backend registers. The
  /// flutter_edge_ai_speech backends resolve their catalog's repos only: the
  /// first catalog model of the repo, in catalog order, and of it the
  /// variant `CatalogModel.variantFor` picks for this platform: the first
  /// in catalog order that runs here, which for the catalog's models is the
  /// f32 build on CPU and GPU alike. Install another build (i8, or one
  /// compiled for an NPU) with [fromCatalog]. Such a
  /// variant installs exactly as [fromCatalog] of it does (its pin, its
  /// checks, `InstallationInfo.catalogVariant`), and which one is printed,
  /// in release builds too. Another repo goes through
  /// `modelFromNetwork(…).tokenizerFromNetwork(…).ofType(…)`. Not on the web
  /// (no speech backend runs there).
  ///
  /// Before anything downloads, [install] throws [StateError] when no STT
  /// backend that resolves repos is registered, when none resolves [repo],
  /// or when the resolution names no recognizer type, no tokenizer, or a
  /// file besides the model and its tokenizer; [ArgumentError] when a type
  /// given with [ofType] is not the resolved one, or a resolved file's name
  /// is not its URL's; and [UnsupportedError] when no build of [repo] runs
  /// on this platform. The resolved sizes are checked before the model
  /// becomes active. The returned installation's `runtime` carries the
  /// resolved runtime defaults. [token] is used for the resolution and both
  /// downloads; without it, the token passed to `FlutterEdgeAi.initialize`
  /// is used for huggingface.co. Any later source setter replaces it.
  /// Throws [ArgumentError] here for a [repo] that is not a repo id.
  SttInstallationBuilder fromHuggingFace(String repo, {String? token}) {
    final id = huggingFaceRepoOf(repo);
    _modelSource = null;
    _tokenizerSource = null;
    _modelExpected = const FileExpectation();
    _tokenizerExpected = const FileExpectation();
    // A type fromCatalog set came with its variant, not from the app.
    if (_catalogVariant != null) _sttModelType = null;
    _catalogVariant = null;
    _hfRepo = id;
    _hfToken = token;
    return this;
  }

  /// Install a model registry build: its pinned model and tokenizer URLs,
  /// its type and sizes. The sizes are checked before the model becomes
  /// active (not on the web), and [withProgress] weights by them without asking the network.
  ///
  /// An STT model's files are installed under their URL's file names, so
  /// [install] throws [ArgumentError] for a variant that names them
  /// otherwise, and [UnsupportedError] for one whose `backendsHere` is empty;
  /// both before anything downloads. When another active model (of another
  /// slot or role, or one the 2.8 path installed) reads a file of the same
  /// name from another source, [install] throws [StateError] before the
  /// download (not on the web), naming that model and the call that
  /// uninstalls it: uninstall it first. The active STT model of its own slot
  /// is replaced instead (see [install]).
  ///
  /// Natively the installation is pinned to the variant's catalog: only that
  /// catalog's provider loads it, and a catalog install over an installation
  /// another catalog pinned throws [ModelStorageException] (operation
  /// `catalogPin`) before any byte. The web keeps no pin.
  ///
  /// Before anything downloads, [install] also throws [StateError] when the
  /// variant's catalog's provider is not registered, or is and declines the
  /// model (it asks the registered providers' `modelCatalog` and
  /// `canHandle`): no other provider approves it.
  SttInstallationBuilder fromCatalog(SttVariant variant, {String? token}) {
    // Both files' values first: a refused one leaves the builder as it was.
    for (final file in variant.files) {
      FileExpectation.checked(size: file.sizeBytes);
    }
    modelFromNetwork(
      variant.model.url,
      token: token,
      expectedSize: variant.model.sizeBytes,
    );
    tokenizerFromNetwork(
      variant.tokenizer.url,
      token: token,
      expectedSize: variant.tokenizer.sizeBytes,
    );
    ofType(variant.type);
    _catalogVariant = variant;
    return this;
  }

  // === Model source setters ===

  /// Set model source from network URL (HTTP/HTTPS)
  ///
  /// [expectedSize]: the file's size in bytes once downloaded, checked on
  /// every install before the model becomes active, a file installed earlier
  /// included. A file of another size is deleted with its record and
  /// [install] throws [ModelValidationException]; a negative size throws
  /// [ArgumentError] here. With it set, [install] throws [StateError] before
  /// the download when it would replace a file of this name that an active
  /// model of any kind reads (one not installed yet, or installed from
  /// another source): uninstall that model first. On the web neither is
  /// checked.
  SttInstallationBuilder modelFromNetwork(
    String url, {
    String? token,
    int? expectedSize,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final expected = FileExpectation.checked(size: expectedSize);
    _modelSource = ModelSource.network(url, authToken: token);
    _catalogVariant = null;
    _hfRepo = null;
    _modelExpected = expected;
    return this;
  }

  /// Set model source from Flutter asset
  SttInstallationBuilder modelFromAsset(String path) {
    _modelSource = ModelSource.asset(path);
    _catalogVariant = null;
    _hfRepo = null;
    _modelExpected = const FileExpectation();
    return this;
  }

  /// Set model source from bundled native resource
  SttInstallationBuilder modelFromBundled(String resourceName) {
    _modelSource = ModelSource.bundled(resourceName);
    _catalogVariant = null;
    _hfRepo = null;
    _modelExpected = const FileExpectation();
    return this;
  }

  /// Set model source from external file path
  SttInstallationBuilder modelFromFile(String path) {
    _modelSource = ModelSource.file(path);
    _catalogVariant = null;
    _hfRepo = null;
    _modelExpected = const FileExpectation();
    return this;
  }

  // === Tokenizer source setters ===

  /// Set tokenizer source from network URL (HTTP/HTTPS).
  ///
  /// [token] optional auth token for the URL (e.g. HuggingFace).
  ///
  /// [expectedSize] as for [modelFromNetwork].
  SttInstallationBuilder tokenizerFromNetwork(
    String url, {
    String? token,
    int? expectedSize,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final expected = FileExpectation.checked(size: expectedSize);
    _tokenizerSource = ModelSource.network(url, authToken: token);
    _catalogVariant = null;
    _hfRepo = null;
    _tokenizerExpected = expected;
    return this;
  }

  /// Set tokenizer source from a Flutter asset.
  SttInstallationBuilder tokenizerFromAsset(String path) {
    _tokenizerSource = ModelSource.asset(path);
    _catalogVariant = null;
    _hfRepo = null;
    _tokenizerExpected = const FileExpectation();
    return this;
  }

  /// Set tokenizer source from a bundled native resource.
  SttInstallationBuilder tokenizerFromBundled(String resourceName) {
    _tokenizerSource = ModelSource.bundled(resourceName);
    _catalogVariant = null;
    _hfRepo = null;
    _tokenizerExpected = const FileExpectation();
    return this;
  }

  /// Set tokenizer source from an external file path.
  SttInstallationBuilder tokenizerFromFile(String path) {
    _tokenizerSource = ModelSource.file(path);
    _catalogVariant = null;
    _hfRepo = null;
    _tokenizerExpected = const FileExpectation();
    return this;
  }

  // === Model family selection ===

  /// Set the STT model family ([SttModelType]) this install represents.
  ///
  /// Required — mirrors [InferenceModelSpec.modelType]. Carried on the
  /// installed [SttModelSpec] so a single generic backend can select the
  /// right [SttModelProfile] runtime pipeline instead of hardcoding one model.
  SttInstallationBuilder ofType(SttModelType sttModelType) {
    if (_catalogVariant?.type != sttModelType) _catalogVariant = null;
    _sttModelType = sttModelType;
    return this;
  }

  // === Progress callbacks ===

  /// Progress of the whole install, 0 to 100, by bytes across the model and
  /// its tokenizer, as `TtsInstallationBuilder.withProgress` counts: sizes
  /// read before the first download (a HEAD request per network file unless
  /// its `expectedSize` is set, none on the web; the disk for files installed
  /// already), files
  /// installed already counted from the start, every file the same weight
  /// when a size is unknown. Values only rise, and a successful install ends
  /// with 100 once the model is active.
  SttInstallationBuilder withProgress(void Function(int progress) onProgress) {
    _onProgress = onProgress;
    return this;
  }

  /// Add model file progress callback
  SttInstallationBuilder withModelProgress(
    void Function(int progress) onProgress,
  ) {
    _onModelProgress = onProgress;
    return this;
  }

  /// Add tokenizer file progress callback
  SttInstallationBuilder withTokenizerProgress(
    void Function(int progress) onProgress,
  ) {
    _onTokenizerProgress = onProgress;
    return this;
  }

  /// Set cancellation token for this installation
  ///
  /// The same token will be used for both model and tokenizer downloads.
  SttInstallationBuilder withCancelToken(CancelToken cancelToken) {
    _cancelToken = cancelToken;
    return this;
  }

  /// Execute the installation and automatically set as active STT model
  ///
  /// Returns [SttInstallation] with details about the installed model.
  ///
  /// Throws:
  /// - [StateError] if model or tokenizer source not configured, or [ofType]
  ///   was not called, and, before the download, when a file with an
  ///   `expectedSize` would replace one another model reads (one of another
  ///   slot or role, or an active model of its slot that the 2.8 path
  ///   installed; not on the web); and after the download when the model it
  ///   replaces did not close in time (see below)
  /// - [UnsupportedError] or [ArgumentError] for a [fromCatalog] variant that
  ///   cannot be installed here (see [fromCatalog]); [UnsupportedError] on
  ///   the web for a file over 2 GiB unless the app uses
  ///   `WebStorageMode.streaming`
  /// - [ModelValidationException] if a file is not its `expectedSize` once
  ///   installed (the first such file is then deleted with its record,
  ///   unless an active model reads it)
  /// - [DownloadCancelledException] if cancelled via cancelToken
  /// - [Exception] on installation failure
  ///
  /// Over the active STT model of its own slot (the same model file), the new
  /// one is installed first, in its own directory, made active, and the old one
  /// is removed after it. The recognizer `getActiveStt` built from the old one,
  /// the handle the app holds included, is closed first: a running
  /// transcription ends first, and `getActiveStt` waits until then. When that
  /// close does not end in time, [install] throws [StateError]: the new one is
  /// installed but not active, and calling [install] again makes it active
  /// without a download.
  ///
  /// Note: This method is idempotent - a file already installed from the same
  /// source is skipped and the spec is just (re-)set as active. One installed
  /// from another source is installed again: a download from another URL —
  /// compared without its query and token, so a version told apart only by
  /// the query is not —, or a file the app picked from another path. On
  /// Android, iOS and desktop core's earlier copy of it is deleted once the
  /// new file is active (or at the next start), never a file the app
  /// installed with `fromFile`; a download that would land on such a file
  /// throws a [ModelStorageException] instead.
  ///
  /// With [activate] false the files are installed as usual, but the model
  /// does not become the active speech recognizer: the active one stays as
  /// it was, and the returned installation's `installationId` is what
  /// `FlutterEdgeAi.activateStt` takes later. An install with [activate]
  /// false that would replace a file the active speech recognizer reads
  /// throws a [StateError].
  Future<SttInstallation> install({bool activate = true}) async {
    // Check cancellation before starting
    _cancelToken?.throwIfCancelled();
    // The builder's sources, or what a Hugging Face repo resolves to: never
    // written back, so a retry, or another setter, starts from the builder.
    var (
      :modelSource,
      :tokenizerSource,
      :sttType,
      :modelExpected,
      :tokenizerExpected,
      :catalogVariant,
      :runtime,
    ) = switch (_hfRepo) {
      final repo? => await _resolve(repo),
      null => (
        modelSource: _modelSource,
        tokenizerSource: _tokenizerSource,
        sttType: _sttModelType,
        modelExpected: _modelExpected,
        tokenizerExpected: _tokenizerExpected,
        catalogVariant: _catalogVariant,
        runtime: null,
      ),
    };
    if (catalogVariant case final variant?) {
      checkCatalogVariant(variant);
      // Core keeps STT files under their URL's file names.
      for (final file in variant.files) {
        final urlName = InferenceModelFile.fromSource(
          ModelSource.network(file.url),
        ).filename;
        if (urlName != file.installFilename) {
          throw ArgumentError.value(
            variant,
            'variant',
            '${variant.id} installs "${file.installFilename}", but an STT '
                'model\'s file is installed under its URL\'s file name '
                '"$urlName"',
          );
        }
      }
    }

    if (modelSource == null || tokenizerSource == null) {
      throw StateError(
        'Both model and tokenizer required. Use modelFromNetwork() and tokenizerFromNetwork().',
      );
    }

    final sttModelType = sttType;
    if (sttModelType == null) {
      throw StateError(
        'ofType(SttModelType) is required. Use e.g. ofType(SttModelType.moonshine) '
        'so the STT backend knows which runtime profile to use.',
      );
    }

    final effectiveTokenizerSource = tokenizerSource;

    // Create spec
    final modelFile = SttModelFile.fromSource(modelSource);
    final spec = SttModelSpec(
      name: FileNameUtils.getBaseName(modelFile.filename),
      modelSource: modelSource,
      tokenizerSource: effectiveTokenizerSource,
      sttModelType: sttModelType,
      replacePolicy: ModelReplacePolicy.keep,
    );

    // A catalog install's own provider decides first (design 13.3), before
    // the web's size limit, as for every role.
    if (catalogVariant case final variant?) {
      refuseWithoutCatalogProvider(spec, variant);
    }
    // What each file must be, by its index in spec.files (model, tokenizer).
    final expectations = [modelExpected, tokenizerExpected];
    final expected = {
      for (final (i, file) in spec.files.indexed)
        file.filename: expectations[i],
    };
    refuseTooLargeForWebCache(expected);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeBefore = activeModelsOf(manager);
    final known = {
      for (final (i, file) in spec.files.indexed)
        file.prefsKey: ?expectations[i].size,
    };
    final perFile = [_onModelProgress, _onTokenizerProgress];
    BundleProgress? progress;
    List<void Function(int percent)?> perFileProgress() => [
      for (var i = 0; i < spec.files.length; i++)
        // The bundle's progress is made once the path is known.
        if (perFile[i] == null && _onProgress == null)
          null
        else
          (int percent) {
            perFile[i]?.call(percent);
            progress?.report(i, percent);
          },
    ];

    CopyRelease? release;
    final v2Draft = await installThroughV2(
      spec,
      catalog: catalogVariant,
      expected: expected,
      active: activeBefore,
      activates: activate,
      cancelToken: _cancelToken,
      beforeInstalling: (ready) async {
        await keepingActiveModelV2(spec, activate: activate);
        progress = await startBundleProgressOf(
          _onProgress,
          spec.files,
          ready: ready,
          known: known,
          cancelToken: _cancelToken,
          bundle: spec.name,
        );
      },
      progress: perFileProgress(),
    );
    if (v2Draft == null &&
        // Refused before anything changes: the clear uninstalls this model's
        // install storage v2 installation, if any.
        !await prepareLegacyInstall(
          spec,
          check: () async => refuseReplacingActive(
            keepingActiveModel(
              spec,
              await planInstall(spec.files),
              activate: activate,
            ),
            expected,
            activeBefore,
          ),
        )) {
      final steps = await planInstall(spec.files);
      progress = await startBundleProgress(
        _onProgress,
        steps,
        known: known,
        cancelToken: _cancelToken,
        bundle: spec.name,
      );
      // The model, then its tokenizer, each by its own record (see
      // install_rule.dart).
      release = await installPlanned(
        steps,
        modelType: repo.ModelType.stt,
        cancelToken: _cancelToken,
        progress: perFileProgress(),
        onFileDone: (i) => progress?.report(i, 100),
      );
      _cancelToken?.throwIfCancelled();
      await verifyInstalledFiles(spec, expected, active: activeBefore);
      // On the 2.8 path a cancel stops it before it is made active; a v2
      // install is complete once published.
      _cancelToken?.throwIfCancelled();
    }

    // AUTO-SET as active STT model (even if already installed)
    await activateReplacing(
      manager,
      spec,
      draft: v2Draft,
      activate: activate,
      release: release,
    );
    progress?.complete();

    edgeAiLog(
      '✅ STT model installed${activate ? ' and set as active' : ''}: '
      '${spec.name}',
    );

    return withInstallationId(
      SttInstallation(spec: spec, runtime: runtime),
      spec,
      draft: v2Draft,
    );
  }

  /// What the Hugging Face repo [repo] resolves to (see [fromHuggingFace]):
  /// a catalog variant's sources, sizes and type as [fromCatalog] sets them,
  /// or the resolver's own files; the builder itself is left as it is.
  Future<
    ({
      ModelSource? modelSource,
      ModelSource? tokenizerSource,
      SttModelType? sttType,
      FileExpectation modelExpected,
      FileExpectation tokenizerExpected,
      SttVariant? catalogVariant,
      ModelRuntimeDefaults? runtime,
    })
  >
  _resolve(String repo) async {
    final token = _hfToken;
    final (model: r, :variant) = await resolveSpeechRepo(
      repo,
      type: ModelManagementType.stt,
      token: token,
      cancelToken: _cancelToken,
      install: 'modelFromNetwork(…).tokenizerFromNetwork(…).ofType(…)',
    );
    final family = r.family;
    if (family is! SttModelType) {
      throw StateError(
        'The Hugging Face resolver for "$repo" named no recognizer type '
        '(${family ?? 'none'}): install it with modelFromNetwork, '
        'tokenizerFromNetwork and ofType.',
      );
    }
    if (_sttModelType case final asked? when asked != family) {
      throw ArgumentError.value(
        asked,
        'ofType',
        '"$repo" is a ${family.name} model; it cannot be installed as '
            '${asked.name}',
      );
    }
    if (variant is SttVariant) {
      sayResolvedVariant(repo, variant);
      return (
        modelSource: ModelSource.network(variant.model.url, authToken: token),
        tokenizerSource: ModelSource.network(
          variant.tokenizer.url,
          authToken: token,
        ),
        sttType: variant.type,
        modelExpected: FileExpectation.checked(size: variant.model.sizeBytes),
        tokenizerExpected: FileExpectation.checked(
          size: variant.tokenizer.sizeBytes,
        ),
        catalogVariant: variant,
        runtime: r.runtime,
      );
    }
    final listed =
        r.files ??
        [
          ResolvedHfFile(
            name: r.file,
            url: r.url,
            sha256: r.sha256,
            sizeBytes: r.sizeBytes,
          ),
        ];
    final tokenizerName =
        r.tokenizerFile ??
        (throw StateError(
          'The Hugging Face resolver for "$repo" named no tokenizer, which '
          'every STT model has.',
        ));
    // An STT model is its model and its tokenizer: a resolver that lists
    // more is refused, not cut down.
    final extra = [
      for (final f in listed)
        if (f.name != r.file && f.name != tokenizerName) f.name,
    ];
    if (extra.isNotEmpty) {
      throw StateError(
        'The Hugging Face resolver for "$repo" lists ${extra.join(', ')} '
        'beside the model and its tokenizer, which an STT model does not '
        'take.',
      );
    }
    ResolvedHfFile fileNamed(String name) =>
        listed.where((f) => f.name == name).firstOrNull ??
        (throw StateError(
          'The Hugging Face resolver for "$repo" names $name but does not '
          'list it.',
        ));
    final model = fileNamed(r.file);
    final tokenizer = fileNamed(tokenizerName);
    // Core keeps an STT file under its URL's file name: one the resolver
    // names otherwise is refused, as a catalog variant's is.
    for (final f in [model, tokenizer]) {
      FileNameUtils.validatePortableFileNameSegment(f.name);
      final urlName = SttModelFile.fromSource(
        ModelSource.network(f.url),
      ).filename;
      if (f.name != urlName) {
        throw ArgumentError.value(
          repo,
          'repo',
          'its resolver installs "${f.name}" from a URL named "$urlName"; an '
              'STT file is installed under its URL\'s file name',
        );
      }
    }
    return (
      modelSource: ModelSource.network(model.url, authToken: token),
      tokenizerSource: ModelSource.network(tokenizer.url, authToken: token),
      sttType: family,
      modelExpected: FileExpectation.checked(size: model.sizeBytes),
      tokenizerExpected: FileExpectation.checked(size: tokenizer.sizeBytes),
      catalogVariant: null,
      runtime: r.runtime,
    );
  }
}

/// Result of STT model installation
class SttInstallation {
  final SttModelSpec spec;

  /// Overridable runtime defaults from the source the model was installed
  /// from, to pass as `FlutterEdgeAi.getActiveStt(defaults:)`: those a
  /// Hugging Face resolution names ([SttInstallationBuilder.fromHuggingFace]),
  /// else null (a catalog variant's are on its `runtimeDefaults`). Not
  /// persisted.
  final ModelRuntimeDefaults? runtime;

  SttInstallation({required this.spec, this.runtime});

  /// Model ID (filename without extension)
  String get modelId => spec.name;

  /// Its installation's id: what `FlutterEdgeAi.listInstallations` lists it
  /// under, and what the activations and uninstalls by id take. For a model
  /// with no installation of its own (installed with `fromFile` or
  /// `fromBundled`, or on the web), the id of its main file's entry there,
  /// which is not made active by it.
  String get installationId => installationIdOfResult(this, spec);
}
