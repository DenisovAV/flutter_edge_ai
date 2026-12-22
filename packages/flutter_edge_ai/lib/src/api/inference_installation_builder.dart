import 'package:flutter_edge_ai/src/api/install_expectations.dart';
import 'package:flutter_edge_ai/src/api/installations.dart'
    show installationIdOfResult, withInstallationId;
import 'package:flutter_edge_ai/src/api/v2_route.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/model_activation.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

/// Fluent builder for inference model installation
///
/// Provides type-safe API for installing inference models with optional LoRA weights.
/// Automatically sets the installed model as the active inference model.
///
/// Usage:
/// ```dart
/// await FlutterEdgeAi.installModel(
///   modelType: ModelType.gemmaIt,
///   fileType: ModelFileType.litertlm,
/// )
///   .fromNetwork('https://example.com/model.litertlm', token: 'hf_...')
///   .withProgress((progress) => print('$progress%'))
///   .install();
/// ```
class InferenceInstallationBuilder {
  // Null until given or taken from a catalog variant ([fromCatalog]); a
  // Hugging Face repo can resolve it ([fromHuggingFace]).
  ModelType? _modelType;
  ModelFileType? _givenFileType;
  ModelFileType get _fileType => _givenFileType ?? ModelFileType.task;

  ModelSource? _modelSource;
  ModelSource? _loraSource;

  /// The name the network file is installed under (`fromNetwork(filename:)`).
  String? _filename;

  /// What the network file must be once installed.
  FileExpectation _expected = const FileExpectation();

  /// The catalog variant this builder installs (`installModelFromCatalog`).
  InferenceVariant? _catalogVariant;
  void Function(int progress)? _onProgress;
  CancelToken? _cancelToken;

  // Deferred Hugging Face resolution — set by `fromHuggingFace(repo)` with no
  // `file`. The manifest is resolved in `install()`, not here, because
  // resolution is async and builder setters are synchronous. Mutually exclusive
  // with [_modelSource]: every other `fromX()` setter clears [_hfRepo], and the
  // deferred `fromHuggingFace` clears [_modelSource], so the last-called source
  // always wins.
  String? _hfRepo;
  String? _hfToken;
  bool? _hfForeground;
  PreferredBackend? _hfBackend;

  /// Create builder with model identity. `modelType` may be left out for
  /// [fromCatalog] and [fromHuggingFace], which take it from the model;
  /// [fileType] is `ModelFileType.task` when left out, or the catalog
  /// variant's.
  InferenceInstallationBuilder({this._modelType, ModelFileType? fileType})
    : _givenFileType = fileType;

  /// Install an LLM model registry build: its model and file type, its
  /// pinned URL, the name the file is installed under and its size, which is
  /// checked before the model becomes active (not on the web, where the
  /// browser keeps the file). On the web a file over 2 GiB is refused before
  /// it downloads in every storage mode but `WebStorageMode.streaming`, the
  /// one that holds it. A built-in OS model's variant registers it under its
  /// model id.
  ///
  /// [token] is used for the download; without it, the token passed to
  /// `FlutterEdgeAi.initialize` is used for huggingface.co. [foreground] is
  /// [fromNetwork]'s.
  ///
  /// The variant's model and file type are written into the builder as if
  /// `installModel` had been given them: a source set after this call
  /// (`.fromCatalog(variant).fromNetwork(url)`) replaces the variant's file
  /// and is installed with those types.
  ///
  /// Throws [ArgumentError] when `installModel` was given a `modelType` or
  /// `fileType` other than the variant's. [install] throws
  /// [UnsupportedError], before anything downloads, for a variant whose
  /// `backendsHere` is empty (it does not run in this runtime).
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
  InferenceInstallationBuilder fromCatalog(
    InferenceVariant variant, {
    String? token,
    bool? foreground,
  }) {
    for (final (name, given, own) in [
      ('modelType', _modelType, variant.modelType),
      ('fileType', _givenFileType, variant.fileType),
    ]) {
      if (given != null && given != own) {
        throw ArgumentError.value(given, name, '${variant.id} is ${own.name}');
      }
    }
    if (variant.file case final file?) {
      fromNetwork(
        file.url,
        token: token,
        foreground: foreground,
        filename: file.installFilename,
        expectedSize: file.sizeBytes,
      );
    } else if (variant.fileType == ModelFileType.builtIn) {
      // The operating system provides it: registered under its model id,
      // as the built-in packages name theirs
      // (`ModelSource.bundled('gemini-nano')`).
      fromBundled(variant.modelId);
    }
    _modelType = variant.modelType;
    _givenFileType = variant.fileType;
    _catalogVariant = variant;
    return this;
  }

  /// Set model source from network URL (HTTP/HTTPS)
  ///
  /// Parameters:
  /// - [url]: The HTTP/HTTPS URL to download from
  /// - [token]: Optional authentication token (e.g., HuggingFace token)
  /// - [foreground]: Android foreground service mode (shows notification, no timeout)
  ///   - null (default): NO foreground service — this branch configures no
  ///     notification, and the platform needs one before it starts the service
  ///   - true: always use foreground
  ///   - false: never use foreground
  /// - [filename]: the name the file is installed under instead of the URL's
  ///   file name, with the same extension. `isModelInstalled`,
  ///   `getModelPath` and `uninstallModel` then take this name.
  /// - [expectedSize]: the file's size in bytes once downloaded, checked on
  ///   every install before the model becomes active, a file installed
  ///   earlier included. A file of another size is deleted with its record
  ///   and [install] throws [ModelValidationException]; a negative size
  ///   throws [ArgumentError] here. With it set, [install] throws
  ///   [StateError] before the download when it would replace a file of
  ///   this name that another model reads (of another slot or role, or one
  ///   the 2.8 path installed): uninstall that model first. The active model
  ///   of its own slot is replaced instead (see [install]).
  ///   On the web neither is checked.
  InferenceInstallationBuilder fromNetwork(
    String url, {
    String? token,
    bool? foreground,
    String? filename,
    int? expectedSize,
  }) {
    final expected = FileExpectation.checked(size: expectedSize);
    _clearSource();
    _modelSource = ModelSource.network(
      url,
      authToken: token,
      foreground: foreground,
    );
    _filename = filename;
    _expected = expected;
    return this;
  }

  /// Set model source from Flutter asset
  ///
  /// Path should be relative to assets directory.
  /// Handles 'assets/' prefix automatically.
  InferenceInstallationBuilder fromAsset(String path) {
    _clearSource();
    _modelSource = ModelSource.asset(path);
    return this;
  }

  /// Set model source from bundled native resource
  ///
  /// Platform-specific paths:
  /// - Android: assets/models/{resourceName}
  /// - iOS: Bundle.main.path(forResource:)
  /// - Web: /assets/{resourceName}
  InferenceInstallationBuilder fromBundled(String resourceName) {
    _clearSource();
    _modelSource = ModelSource.bundled(resourceName);
    return this;
  }

  /// Set model source from external file path
  ///
  /// File must exist at the specified absolute path.
  /// Use case: User-provided models via file picker
  InferenceInstallationBuilder fromFile(String path) {
    _clearSource();
    _modelSource = ModelSource.file(path);
    return this;
  }

  /// What a source setter replaces: the earlier source's install name,
  /// expectations and catalog variant, and a pending deferred resolve (an
  /// explicit source cancels it).
  void _clearSource() {
    _filename = null;
    _expected = const FileExpectation();
    _catalogVariant = null;
    _hfRepo = null;
    _hfToken = null;
    _hfForeground = null;
    _hfBackend = null;
  }

  /// Set model source from a Hugging Face repo. Two modes:
  ///
  /// **Explicit file** (pass [file]): builds
  /// `https://huggingface.co/<repo>/resolve/<revision>/<file>` and installs it
  /// via the network path. [file] may contain `/` for a repo that nests
  /// variants in subfolders (e.g. `int4/model.litertlm`); each segment is
  /// URL-encoded independently so the path structure survives. Use this when
  /// you know the exact path (and optionally a pinned [revision]).
  ///
  /// **Manifest (one-call)** (OMIT [file]): resolves the repo's deployment
  /// manifest internally at [install] time — via the resolver registered for
  /// this builder's `fileType` (see [FlutterEdgeAi.resolveHuggingFace]) — then
  /// installs the resolved, revision-pinned variant and returns the manifest's
  /// overridable runtime defaults on [InferenceInstallation.runtime]:
  /// ```dart
  /// final install = await FlutterEdgeAi
  ///     .installModel(modelType: ModelType.general, fileType: ModelFileType.litertlm)
  ///     .fromHuggingFace('org/repo')            // no file — resolve the manifest
  ///     .install();
  /// final model = await FlutterEdgeAi.getActiveModel(defaults: install.runtime);
  /// ```
  /// Notes on the manifest mode:
  /// - [revision] must be left `'main'`: the registered resolver owns the pin
  ///   (it builds a revision-pinned URL). Passing a non-`'main'` [revision]
  ///   without a [file] throws [ArgumentError].
  /// - The resolver's own behavior surfaces from [install]: `.onnx` resolves
  ///   and installs an ORT-GenAI model DIRECTORY (via the HF file tree), while
  ///   `.builtIn` throws `UnsupportedError` (the OS owns the weights — there is
  ///   no Hugging Face file) — naming the repo.
  /// - Unlike other sources, this requires NETWORK access at [install] even if
  ///   the model is already installed (the variant filename is only known after
  ///   the manifest fetch). For offline-safe idempotent installs, cache the
  ///   `ResolvedHfModel` yourself and install from `fromNetwork(r.url)`.
  /// - `modelType`: pass `ModelType.general` to let the manifest decide the
  ///   family; pass a SPECIFIC type to keep your choice (it wins over the
  ///   manifest, and any disagreement is surfaced in [InferenceInstallation.notes]).
  /// - A [CancelToken] set via `withCancelToken` cannot interrupt the manifest
  ///   fetch itself (the resolver takes no token); cancellation is honoured
  ///   immediately after the fetch returns, before the download starts.
  /// - [preferredBackend] is passed to the resolver as its hint. Which
  ///   resolvers read it, and how, is theirs to say: the `.litertlm` manifest
  ///   resolver installs a variant that lists that backend (even one the
  ///   manifest recommends for another platform) and, when none does, keeps
  ///   its own choice and says so in [InferenceInstallation.notes]; the ONNX
  ///   resolver (`flutter_edge_ai_onnx`, from its release that requires core
  ///   2.9.0) installs the folder built for that backend (a WebGPU or generic
  ///   GPU export for `gpu` on macOS) and, when it cannot (Android included,
  ///   where its WebGPU is off),
  ///   installs the CPU/mobile one and says why in the notes; a resolver that
  ///   does not read it resolves as without it. The backend the resolver
  ///   reports for what it installed is
  ///   returned unchanged on [InferenceInstallation.runtime]
  ///   (`preferredBackend`, null when it reports none), which is what
  ///   `getActiveModel(defaults: install.runtime)` loads on. Left null, the
  ///   resolver chooses as it always has. The hint picks the file, so passing
  ///   it with a [file] throws [ArgumentError] (as [revision] without a
  ///   [file] does).
  ///
  /// The plugin already applies the configured HuggingFace token to
  /// `huggingface.co` URLs for gated repos, so [token] is only needed to
  /// override it (it is also threaded into the manifest fetch).
  InferenceInstallationBuilder fromHuggingFace(
    String repo, {
    String? file,
    String revision = 'main',
    String? token,
    bool? foreground,
    PreferredBackend? preferredBackend,
  }) {
    // Fail loud at the seam — an empty repo would otherwise build a URL that
    // only 404s (or, worse, saves a CDN error page as the model) far downstream.
    if (repo.trim().isEmpty) {
      throw ArgumentError.value(repo, 'repo', 'must be a non-empty "org/name"');
    }
    if (file == null) {
      // Manifest mode: defer resolution to install(). The resolver builds the
      // revision-pinned URL, so a caller-supplied non-'main' revision here has
      // nowhere to go — reject it loudly rather than silently dropping the pin.
      if (revision != 'main') {
        throw ArgumentError.value(
          revision,
          'revision',
          'cannot be set without an explicit `file`: the registered resolver '
              'owns the revision pin. Pass `file:` to install a specific path '
              'at a specific revision, or register the resolver with the '
              'revision you want.',
        );
      }
      _clearSource();
      _modelSource = null; // cancel any earlier explicit source
      _hfRepo = repo;
      _hfToken = token;
      _hfForeground = foreground;
      _hfBackend = preferredBackend;
      return this;
    }
    if (file.trim().isEmpty) {
      throw ArgumentError.value(
        file,
        'file',
        'must be a non-empty repo-relative path (or omit `file` to resolve the '
            'repo manifest)',
      );
    }
    // An explicit file is installed as named: nothing is resolved, so a
    // backend hint would be dropped without a word.
    if (preferredBackend != null) {
      throw ArgumentError.value(
        preferredBackend,
        'preferredBackend',
        'cannot be set with an explicit `file`: the hint picks which file or '
            'folder of the repo to install. Omit `file` to let the resolver '
            'pick the variant for this backend, or omit `preferredBackend` to '
            'install the file you named.',
      );
    }
    final encodedPath = file.split('/').map(Uri.encodeComponent).join('/');
    final url = 'https://huggingface.co/$repo/resolve/$revision/$encodedPath';
    return fromNetwork(url, token: token, foreground: foreground);
  }

  /// Optional: Add LoRA weights from custom source
  InferenceInstallationBuilder withLora(ModelSource loraSource) {
    _loraSource = loraSource;
    return this;
  }

  /// Convenience: Add LoRA weights from network URL
  InferenceInstallationBuilder withLoraFromNetwork(
    String url, {
    String? token,
  }) {
    _loraSource = ModelSource.network(url, authToken: token);
    return this;
  }

  /// Convenience: Add LoRA weights from asset
  InferenceInstallationBuilder withLoraFromAsset(String path) {
    _loraSource = ModelSource.asset(path);
    return this;
  }

  /// Convenience: Add LoRA weights from bundled resource
  InferenceInstallationBuilder withLoraFromBundled(String resourceName) {
    _loraSource = ModelSource.bundled(resourceName);
    return this;
  }

  /// Convenience: Add LoRA weights from file
  InferenceInstallationBuilder withLoraFromFile(String path) {
    _loraSource = ModelSource.file(path);
    return this;
  }

  /// Add progress callback
  ///
  /// Called periodically during installation with the model file's percent:
  /// at most 99 until the file is checked and the model is active (with
  /// `install(activate: false)`: until it is checked), then 100.
  InferenceInstallationBuilder withProgress(
    void Function(int progress) onProgress,
  ) {
    _onProgress = onProgress;
    return this;
  }

  /// Set cancellation token for this installation
  ///
  /// The same token will be used for both model and LoRA downloads.
  ///
  /// Example:
  /// ```dart
  /// final cancelToken = CancelToken();
  ///
  /// final future = FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
  ///   .fromNetwork(url)
  ///   .withCancelToken(cancelToken)
  ///   .install();
  ///
  /// // Cancel from elsewhere
  /// cancelToken.cancel('User cancelled');
  /// ```
  InferenceInstallationBuilder withCancelToken(CancelToken cancelToken) {
    _cancelToken = cancelToken;
    return this;
  }

  /// Execute the installation and, unless [activate] is false, set it as the
  /// active inference model
  ///
  /// Returns [InferenceInstallation] with details about installed model.
  ///
  /// Throws:
  /// - [StateError] if no model source configured, and, before the download,
  ///   when a file with an `expectedSize` would replace one another model reads
  ///   (one of another slot or role, or an active model of its slot that the
  ///   2.8 path installed; not on the web); and after the download when the
  ///   model it replaces did not close in time (see below)
  /// - [UnsupportedError] before the download for a catalog variant that does
  ///   not run here, and on the web for a file over 2 GiB unless the app
  ///   uses `WebStorageMode.streaming`
  /// - [ModelValidationException] if the file is not its `expectedSize` once
  ///   installed (it is then deleted with its record, unless an active
  ///   model reads it)
  /// - [DownloadCancelledException] if cancelled via cancelToken
  /// - [Exception] on installation failure
  ///
  /// Over the active inference model of its own slot (the same model file or
  /// directory), the new one is installed first, in its own directory, made
  /// active, and the old one is removed after it. The model `getActiveModel`
  /// built from the old one, the handle the app holds included, is closed
  /// first: a running generation ends first, and `getActiveModel` waits until
  /// then. When that close does not end in time, [install] throws [StateError]:
  /// the new one is installed but not active, and calling [install] again makes
  /// it active without a download.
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
  /// With [activate] false the file is installed or registered as usual, but
  /// it does not become the active model: `activeModelSpec` stays as it was,
  /// and the returned [InferenceInstallation.spec] is what
  /// `FlutterEdgeAi.openModel` takes. Copies an install replaced are then
  /// released at the next start rather than now. A model is its file name
  /// without the extension ([InferenceInstallation.modelId]), so two files
  /// with the same name are one model, and an install with [activate] false
  /// that would replace a file the active model reads throws a [StateError].
  Future<InferenceInstallation> install({bool activate = true}) async {
    // Check cancellation before starting
    _cancelToken?.throwIfCancelled();
    if (_catalogVariant case final variant?) checkCatalogVariant(variant);

    // Runtime defaults / notes / model family resolved from a Hugging Face
    // manifest (deferred `fromHuggingFace(repo)`). Null/empty for every non-HF
    // source; they ride on the RESULT ([InferenceInstallation]), never on the
    // spec — preserving install-vs-runtime separation.
    ModelRuntimeDefaults? resolvedRuntime;
    List<String> resolvedNotes = const [];
    ModelType? resolvedModelType;
    // A model type left out: a catalog variant gave one; a Hugging Face repo
    // resolves it (general, "no claim", until then); any other source needs
    // it, and nothing is guessed.
    final givenType = _modelType;
    if (givenType == null && _hfRepo == null) {
      throw StateError(
        'installModel() needs a modelType for this source; fromCatalog and '
        'fromHuggingFace take it from the model.',
      );
    }
    final declaredType = givenType ?? ModelType.general;

    // The effective model source. install() is a pure READER of builder state:
    // the deferred-HF resolve below assigns the resolved network source to this
    // LOCAL, never back to `_modelSource`, so reusing a builder instance never
    // sees install() mutate its source mid-flight.
    ModelSource? source = _modelSource;

    // Deferred Hugging Face resolution runs FIRST — before the builtIn /
    // onnx-web branches below, which assume a concrete source. A `.onnx` repo
    // resolves to a directory (or a fileless web model) here; a `.builtIn` repo
    // throws its own clear `UnsupportedError` (the OS owns the weights, no HF
    // file) — either way, before those branches trip over a null source.
    if (_hfRepo != null) {
      final r = await FlutterEdgeAi.resolveHuggingFace(
        _hfRepo!,
        fileType: _fileType,
        token: _hfToken,
        preferredBackend: _hfBackend,
      );
      // The manifest fetch itself is not cancellable (the resolver contract
      // takes no CancelToken) — fail fast here, before the download starts.
      _cancelToken?.throwIfCancelled();

      // Model-family precedence: `ModelType.general` is the conventional "no
      // claim — resolve it for me" value, so the manifest's family wins over it;
      // any SPECIFIC modelType the caller passed wins over the manifest
      // (explicit > manifest, matching `mergeRuntimeDefault`). A real
      // disagreement is surfaced in a RELEASE-visible note — `gemmaLog` is
      // debug-only, so it can't be the only channel.
      // The installer of LLMs takes a language-model family only: a speech
      // family here means the resolver answered for another role.
      final manifestType = switch (r.family) {
        null => null,
        final ModelType type => type,
        final other => throw StateError(
          'The Hugging Face resolver for "$_hfRepo" returned the family '
          '$other (${other.runtimeType}); installModel needs a ModelType, '
          'or null. A resolver of type ModelManagementType.inference must '
          'resolve to a language model.',
        ),
      };
      if (declaredType == ModelType.general) {
        resolvedModelType = manifestType; // may be null → stays general
        resolvedNotes = r.notes;
      } else if (manifestType != null && manifestType != declaredType) {
        resolvedModelType = declaredType; // explicit wins
        final note =
            'Installed as ${declaredType.name} (your explicit choice); the '
            'Hugging Face manifest for "$_hfRepo" declares ${manifestType.name}.';
        resolvedNotes = [...r.notes, note];
        edgeAiLog('ℹ️  $note');
      } else {
        resolvedModelType = declaredType; // agrees, or manifest silent
        resolvedNotes = r.notes;
      }
      for (final note in r.notes) {
        edgeAiLog('ℹ️  Hugging Face ($_hfRepo): $note');
      }

      resolvedRuntime = r.runtime;

      // DIRECTORY model (ORT-GenAI): a set of files that must install together
      // into a per-model subdirectory with bare names (the layout
      // `OgaCreateModel` needs). Self-contained path — download the bundle and
      // return; the single-file flow below never runs.
      if (r.files != null) {
        return _installDirectory(
          r,
          activate: activate,
          modelType: resolvedModelType ?? declaredType,
          runtime: resolvedRuntime,
          notes: resolvedNotes,
        );
      }

      source = ModelSource.network(
        r.url,
        authToken: _hfToken,
        foreground: _hfForeground,
      );
    }

    if (source == null) {
      throw StateError(
        'Model source not configured. Use fromNetwork(), fromAsset(), '
        'fromBundled(), fromFile(), or fromHuggingFace().',
      );
    }

    // Built-in OS models: no file to install. Validate constraints, build the
    // spec, and activate it without touching SourceHandlers (the OS owns the
    // model, nothing to download); the activation runs in the registry's
    // lifecycle lane, so FlutterEdgeAi.initialize() comes first.
    if (_fileType == ModelFileType.builtIn) {
      if (_loraSource != null) {
        throw ArgumentError(
          'LoRA is not supported for built-in OS models (ModelFileType.builtIn).',
        );
      }
      final modelFile = InferenceModelFile.fromSource(source);
      final spec = InferenceModelSpec(
        name: FileNameUtils.getBaseName(modelFile.filename),
        modelSource: source,
        replacePolicy: ModelReplacePolicy.keep,
        modelType: resolvedModelType ?? declaredType,
        fileType: _fileType,
      );
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      // Natively an installation with no file (design 11), activated or not;
      // ensureModelReadyFromSpec publishes it the same way. Nothing on the
      // web, which has no installations. A catalog install pins it (13).
      final v2 = ServiceRegistry.instance.v2Storage;
      final catalog = _catalogVariant;
      if (catalog != null) refuseWithoutCatalogProvider(spec, catalog);
      final before = catalog == null ? null : await v2?.pinOf(spec);
      final published =
          await v2?.publishFileless(
            spec,
            catalog: catalog == null
                ? null
                : (name: catalog.catalogName, variant: catalog.id),
          ) ??
          true;
      // A later release's installation holds it: with nothing made active
      // either, nothing was installed.
      if (!published && !activate) {
        throw ModelStorageException(
          foreignRecordMessage(spec.name),
          null,
          'install',
        );
      }
      if (v2 != null && catalog != null) {
        await closeRepinned(spec, before, catalog.catalogName);
      }
      if (activate) {
        await activateInstalledModel(manager, spec);
      }
      // Nothing downloads: done once registered (and active).
      _onProgress?.call(100);
      edgeAiLog(
        '✅ Built-in model ${activate ? 'set as active' : 'registered'}: '
        '${spec.name}',
      );
      return withInstallationId(
        InferenceInstallation(
          spec: spec,
          runtime: resolvedRuntime,
          notes: resolvedNotes,
        ),
        spec,
      );
    }

    // ONNX on WEB: Transformers.js (@huggingface/transformers) resolves +
    // caches the whole Hugging Face repo itself from a repo id — the model
    // identity is a repo id, not a single downloadable file, so there is
    // nothing for a SourceHandler to fetch. Persist the active identity only,
    // exactly like the built-in path above. This is WEB-ONLY: on native, an
    // ONNX model is a real on-disk directory (genai_config.json + .onnx +
    // tokenizer) that DOES install through the handler path below, so the
    // fileless shortcut must never fire off-web.
    if (kIsWeb && _fileType == ModelFileType.onnx) {
      if (_loraSource != null) {
        throw ArgumentError(
          'LoRA is not supported for ONNX web models (ModelFileType.onnx).',
        );
      }
      final modelFile = InferenceModelFile.fromSource(source);
      final spec = InferenceModelSpec(
        name: FileNameUtils.getBaseName(modelFile.filename),
        modelSource: source,
        replacePolicy: ModelReplacePolicy.keep,
        modelType: resolvedModelType ?? declaredType,
        fileType: _fileType,
      );
      // Transformers.js downloads at load: refused before that as a catalog
      // install without its catalog's provider (design 13.3).
      if (_catalogVariant case final variant?) {
        refuseWithoutCatalogProvider(spec, variant);
      }
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      if (activate) {
        await activateInstalledModel(manager, spec);
      }
      // Transformers.js downloads at load: the install is done once active.
      _onProgress?.call(100);
      edgeAiLog(
        '✅ ONNX web model ${activate ? 'set as active' : 'registered'} '
        '(Transformers.js owns the weights): '
        '${spec.name}',
      );
      return withInstallationId(
        InferenceInstallation(
          spec: spec,
          runtime: resolvedRuntime,
          notes: resolvedNotes,
        ),
        spec,
      );
    }

    // Create spec
    final filename = _filename;
    final modelFile = filename == null
        ? InferenceModelFile.fromSource(source)
        : InferenceModelFile(source: source, filename: filename);
    final spec = InferenceModelSpec(
      name: FileNameUtils.getBaseName(modelFile.filename),
      modelSource: source,
      loraSource: _loraSource,
      replacePolicy: ModelReplacePolicy.keep,
      modelType: resolvedModelType ?? declaredType,
      fileType: _fileType,
      filename: filename,
    );

    // A catalog install's own provider decides first (design 13.3), before
    // the web's size limit, as for every role.
    if (_catalogVariant case final variant?) {
      refuseWithoutCatalogProvider(spec, variant);
    }
    // The model, then its LoRA, each by its own record (see install_rule.dart).
    final expected = {spec.files.first.filename: _expected};
    refuseTooLargeForWebCache(expected);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeBefore = activeModelsOf(manager);
    // The model's percent, held at 99 until the model is checked and active.
    final onProgress = _onProgress;
    final progress = [
      if (onProgress != null) (int percent) => onProgress(percent.clamp(0, 99)),
    ];
    CopyRelease? release;
    final v2Draft = await installThroughV2(
      spec,
      catalog: _catalogVariant,
      expected: expected,
      active: activeBefore,
      activates: activate,
      cancelToken: _cancelToken,
      progress: progress,
      beforeInstalling: (_) => keepingActiveModelV2(spec, activate: activate),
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
      release = await installPlanned(
        steps,
        modelType: repo.ModelType.inference,
        cancelToken: _cancelToken,
        progress: progress,
      );
      // A cancel that lands after the last download still stops the install
      // before the file is checked and made active.
      _cancelToken?.throwIfCancelled();
      await verifyInstalledFiles(spec, expected, active: activeBefore);
      // On the 2.8 path a cancel stops it before it is made active; a v2
      // install is complete once published.
      _cancelToken?.throwIfCancelled();
    }

    // AUTO-SET as active inference model (even if already installed)
    await activateReplacing(
      manager,
      spec,
      draft: v2Draft,
      activate: activate,
      release: release,
    );
    onProgress?.call(100);

    edgeAiLog(
      '✅ Inference model installed${activate ? ' and set as active' : ''}: '
      '${spec.name}',
    );

    return withInstallationId(
      InferenceInstallation(
        spec: spec,
        runtime: resolvedRuntime,
        notes: resolvedNotes,
      ),
      spec,
      draft: v2Draft,
    );
  }

  /// Installs a DIRECTORY (ORT-GenAI) model resolved from a Hugging Face repo:
  /// every file in [r].files is downloaded into a per-model subdirectory
  /// (`<modelId>/<bareLeaf>`) with its bare leaf name — the layout
  /// `OgaCreateModel` needs (`genai_config.json` references its siblings by bare
  /// name; the native loader is handed the directory). Mirrors the TTS bundle
  /// install loop, but subdir-namespaced rather than flat. The active spec's
  /// primary file is `genai_config.json`, so `getModelFilePaths.values.first`
  /// resolves inside the directory and the engine's `File(modelPath).parent` is
  /// exactly that directory.
  Future<InferenceInstallation> _installDirectory(
    ResolvedHfModel r, {
    required bool activate,
    required ModelType modelType,
    required ModelRuntimeDefaults? runtime,
    required List<String> notes,
  }) async {
    // LoRA rides on a single-file inference model; a directory (ORT-GenAI)
    // model has no place to attach it. Reject loudly instead of silently
    // dropping it (mirrors the builtIn / onnx-web paths).
    if (_loraSource != null) {
      throw ArgumentError(
        'LoRA is not supported for directory (ORT-GenAI) models installed via '
        'fromHuggingFace("$_hfRepo").',
      );
    }

    final hfFiles = r.files!;
    final primaryName = r.file; // bare leaf, e.g. genai_config.json

    // The subdirectory name is REQUIRED and must be variant-inclusive — a
    // repo-only fallback would let two execution-provider variants of the same
    // repo (cpu vs cuda) collide in one directory, and the second install's
    // "already installed" skips would activate a spec backed by the other
    // variant's files. The resolver supplies it via
    // FileNameUtils.sanitizeHfDirName(repo, variant: …).
    final modelId = r.directoryName;
    if (modelId == null || modelId.isEmpty) {
      throw ArgumentError(
        'A directory model resolved from "$_hfRepo" must supply '
        'ResolvedHfModel.directoryName (a variant-inclusive subdirectory name); '
        'got none.',
      );
    }
    // The subdir name is interpolated as a path segment (`<modelId>/<leaf>`) and
    // fed to deleteModel's recursive Directory.delete — a traversing modelId
    // (`..`, or one carrying a separator) would escape the storage dir and could
    // delete its parent. `sanitizeHfDirName` guards its own output, but a
    // third-party resolver can supply `directoryName` directly, so re-check here.
    if (modelId == '.' ||
        modelId == '..' ||
        modelId.contains('/') ||
        modelId.contains(r'\')) {
      throw ArgumentError.value(
        modelId,
        'ResolvedHfModel.directoryName',
        'must be a single safe path segment (no "/", "\\", "." or ".." ) — a '
            'traversing name would escape the model storage directory; refusing '
            '"$_hfRepo"',
      );
    }

    // A directory member must be a BARE leaf name. A resolver name with a path
    // separator or a "."/".." segment (e.g. "../victim.onnx") would escape the
    // model directory at both install and delete time — refuse it.
    for (final f in hfFiles) {
      if (!f.isBareLeafName) {
        throw ArgumentError.value(
          f.name,
          'ResolvedHfFile.name',
          'directory model file names must be bare leaf names (no path '
              'separators or "."/".." segments) — refusing "$_hfRepo" file',
        );
      }
    }

    if (!hfFiles.any((f) => f.name == primaryName)) {
      throw StateError(
        'Directory model "$_hfRepo" resolved without its primary file '
        '"$primaryName" in the file list — cannot locate the model directory\'s '
        'entry point.',
      );
    }

    // Belt-and-suspenders: a directory with a genai_config.json but no .onnx
    // GRAPH file installs "successfully" and only fails later inside
    // OgaCreateModel. This checks graph PRESENCE only — not that every weight
    // the graph references (external `.onnx_data`) is included, so a mis-export
    // can still fail at load. The onnx resolver already guards presence, but any
    // resolver could hand us an incomplete set — refuse the no-`.onnx` case here
    // too.
    if (!hfFiles.any((f) => f.name.endsWith('.onnx'))) {
      throw StateError(
        'Directory model "$_hfRepo" has no .onnx graph file among its '
        '${hfFiles.length} files — it cannot load. The resolver returned an '
        'incomplete file set.',
      );
    }

    // Primary first so getModelFilePaths.values.first is the file the engine
    // loads from (its parent dir is what OgaCreateModel is handed).
    final ordered = [
      ...hfFiles.where((f) => f.name == primaryName),
      ...hfFiles.where((f) => f.name != primaryName),
    ];
    final bundle = [
      for (final f in ordered)
        DirectoryBundleFile.member(
          modelId: modelId,
          bareName: f.name,
          primaryName: primaryName,
          source: ModelSource.network(
            f.url,
            authToken: _hfToken,
            foreground: _hfForeground,
          ),
        ),
    ];

    final spec = InferenceModelSpec(
      name: modelId,
      modelSource: bundle.first.source, // the primary (genai_config.json)
      replacePolicy: ModelReplacePolicy.keep,
      modelType: modelType,
      fileType: _fileType,
      directoryFiles: bundle,
    );

    // Each file owns the slice [i/total, (i+1)/total] of the progress and
    // streams within it, so the bar keeps moving during the multi-GB
    // model.onnx download instead of freezing between files. Held at 99, as
    // for a single file, until the model is installed and active.
    // Each member with a size from the resolver is checked once installed.
    final expected = directoryMemberExpectations(modelId, ordered);
    refuseTooLargeForWebCache(expected);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeBefore = activeModelsOf(manager);

    final total = spec.files.length;
    final onProgress = _onProgress;
    void report(double fraction) =>
        onProgress?.call((fraction * 100).round().clamp(0, 99));
    final progress = [
      for (var i = 0; i < total; i++)
        onProgress == null
            ? null
            : (int pct) => report((i + pct / 100) / total),
    ];
    CopyRelease? release;
    final v2Draft = await installThroughV2(
      spec,
      expected: expected,
      active: activeBefore,
      activates: activate,
      cancelToken: _cancelToken,
      progress: progress,
      beforeInstalling: (_) => keepingActiveModelV2(spec, activate: activate),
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
      release = await installPlanned(
        steps,
        modelType: repo.ModelType.inference,
        cancelToken: _cancelToken,
        progress: progress,
        onFileDone: (i) => report((i + 1) / total),
      );
      _cancelToken?.throwIfCancelled();
      await verifyInstalledFiles(spec, expected, active: activeBefore);
      // On the 2.8 path a cancel stops it before it is made active; a v2
      // install is complete once published.
      _cancelToken?.throwIfCancelled();
    }

    await activateReplacing(
      manager,
      spec,
      draft: v2Draft,
      activate: activate,
      release: release,
    );
    onProgress?.call(100);
    edgeAiLog(
      '✅ ONNX directory model installed${activate ? ' and set as active' : ''}: '
      '$modelId',
    );

    return withInstallationId(
      InferenceInstallation(spec: spec, runtime: runtime, notes: notes),
      spec,
      draft: v2Draft,
    );
  }
}

/// Result of inference model installation
class InferenceInstallation {
  final InferenceModelSpec spec;

  /// Overridable runtime defaults resolved from a Hugging Face manifest when
  /// installed via `fromHuggingFace(repo)` (no `file`); `null` for every other
  /// source. Apply the model-level fields with
  /// `getActiveModel(defaults: installation.runtime)`, and forward the two
  /// session-level fields (`thinkingDeclared`, `minOutputTokens`) to `createSession`
  /// yourself.
  ///
  /// EPHEMERAL — not persisted. After an app restart the restored active model
  /// carries no manifest defaults, so re-resolve the manifest (or cache the
  /// `ResolvedHfModel` yourself) to recover these on a later launch.
  final ModelRuntimeDefaults? runtime;

  /// Advisory notes surfaced by the Hugging Face resolver (platform caveats,
  /// known issues); empty for non-HF sources. Also written to the log at
  /// install time. Unmodifiable — the constructor wraps whatever the resolver
  /// handed over, so this never aliases a list a resolver still holds.
  final List<String> notes;

  InferenceInstallation({
    required this.spec,
    this.runtime,
    List<String> notes = const [],
  }) : notes = List.unmodifiable(notes);

  /// Model ID (filename without extension)
  String get modelId => spec.name;

  /// Its installation's id: what `FlutterEdgeAi.listInstallations` lists it
  /// under, and what the activations and uninstalls by id take. For a model
  /// with no installation of its own (installed with `fromFile` or
  /// `fromBundled`, or on the web), the id of its main file's entry there,
  /// which is not made active by it.
  ///
  /// Throws [StateError] for a built-in OS model or an ONNX model on the
  /// web: neither is an installation there, so it has no id.
  String get installationId => installationIdOfResult(this, spec);

  /// Model type (gemmaIt, deepSeek, etc.)
  ModelType get modelType => spec.modelType;

  /// File type (task, binary)
  ModelFileType get fileType => spec.fileType;

  /// Whether LoRA weights were installed
  bool get hasLora => spec.loraSource != null;
}
