import 'package:flutter_edge_ai/src/api/speech_hugging_face.dart'
    show huggingFaceRepoOf, resolveSpeechRepo, sayResolvedVariant;
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/api/installations.dart'
    show installationIdOfResult, withInstallationId;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_edge_ai/src/api/bundle_progress.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart';
import 'package:flutter_edge_ai/src/api/v2_route.dart';
import 'package:flutter_edge_ai/src/api/tts_asset_listing.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

/// Fluent builder for TTS (text-to-speech) model installation.
///
/// The model is a bundle of files installed from one base — [fromNetwork],
/// [fromAsset], [fromFile] or [fromBundled] (the last one called wins) — plus
/// [ofType]: the files of [TtsModelType.manifest]; or a model registry build
/// with [fromCatalog]: the files its variant lists. Automatically sets the
/// installed model as the active TTS model. TTS does not run on web, so
/// [install] throws [UnsupportedError] there.
///
/// Usage:
/// ```dart
/// await FlutterEdgeAi.installTts()
///   .fromNetwork('https://example.com/matcha/', token: 'hf_...')
///   .ofType(TtsModelType.matcha)
///   .withProgress((p) => print('$p%'))
///   .install();
/// ```
class TtsInstallationBuilder {
  TtsBundleBase? _base;
  TtsModelType? _ttsModelType;
  String? _name;
  void Function(int overallPercent)? _onProgress;
  CancelToken? _cancelToken;

  /// Sizes known before the install (by each file's plain manifest name):
  /// used for progress without a HEAD request, and checked before the
  /// voice becomes active.
  Map<String, int>? _knownSizes;

  /// The catalog variant this builder installs ([fromCatalog]).
  TtsVariant? _catalogVariant;

  /// The Hugging Face repo [install] resolves ([fromHuggingFace]), and the
  /// token for it.
  String? _hfRepo;
  String? _hfToken;

  /// Installs the voice of the Hugging Face repo [repo] (`org/name`, or its
  /// `https://huggingface.co/org/name` URL), resolved when [install] runs by
  /// a resolver a TTS backend registers. The flutter_edge_ai_speech backends
  /// resolve their catalog's repos only: the first catalog model of the
  /// repo, in catalog order, and of it the variant `CatalogModel.variantFor`
  /// picks for this platform: the first in catalog order that runs here.
  /// Install another build with [fromCatalog]. Such a variant installs
  /// exactly as
  /// [fromCatalog] of it does (its pin, its checks,
  /// `InstallationInfo.catalogVariant`), and which one is printed, in
  /// release builds too. A voice repo of your own goes through
  /// `fromNetwork(baseUrl).ofType(…)`. Not on the web, where TTS does not
  /// run. The errors [install] throws for it are listed there; the returned
  /// installation's `runtime` carries the resolved runtime defaults. [token]
  /// is used for the resolution and every download; without it, the token
  /// passed to `FlutterEdgeAi.initialize` is used for huggingface.co. Any
  /// later source setter replaces it. Throws [ArgumentError] here for a
  /// [repo] that is not a repo id.
  TtsInstallationBuilder fromHuggingFace(String repo, {String? token}) {
    final id = huggingFaceRepoOf(repo);
    _base = null;
    _knownSizes = null;
    // A type fromCatalog set came with its variant, not from the app.
    if (_catalogVariant != null) _ttsModelType = null;
    _catalogVariant = null;
    _hfRepo = id;
    _hfToken = token;
    return this;
  }

  /// Install a model registry build: exactly the files the variant lists
  /// (`TtsVariant.files`), each from its pinned URL, whatever repository or
  /// order the registry gives them, with its type and the size of every
  /// file. The variant holds every file of the type's
  /// [TtsModelType.manifest] and may list more (a variant whose runtime
  /// profile reads other files too). The sizes are checked before the voice
  /// becomes active, and [withProgress] weights by them without asking the
  /// network.
  ///
  /// Over the active voice of its type, the bundle is installed as a new
  /// installation first, made active, and the old one goes after it (see
  /// [install]).
  ///
  /// [install] throws, before anything downloads, [ArgumentError] for a
  /// variant that lists no file, lacks a file of the type's manifest, lists
  /// a file twice (names that differ only by case are one), or lists a file
  /// under another name than its URL's file name, and when [ofType] named
  /// another type after it; [UnsupportedError] for a variant whose
  /// `backendsHere` is empty. When another active model (another role, or a
  /// voice the 2.8 path installed) reads a file of one of these names, it
  /// throws [StateError] before the download, naming that model and the
  /// call that uninstalls it: uninstall it first. Not on the web, where TTS
  /// does not run.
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
  TtsInstallationBuilder fromCatalog(TtsVariant variant, {String? token}) {
    fromNetwork(variant.baseUrl, token: token);
    _catalogVariant = variant;
    _knownSizes = {
      for (final file in variant.files) file.installFilename: file.sizeBytes,
    };
    return ofType(variant.type);
  }

  /// Base URL the bundle files live under (each manifest filename is
  /// appended to it to derive the per-file network source).
  TtsInstallationBuilder fromNetwork(String baseUrl, {String? token}) {
    _base = TtsNetworkBase(baseUrl, token: token);
    _knownSizes = null;
    _catalogVariant = null;
    _hfRepo = null;
    return this;
  }

  /// Flutter asset directory holding the bundle, laid out like the model's
  /// Hugging Face repo: qwen3 keeps its `tables/` and `voices/` subdirectories,
  /// and Inflect's four reused Matcha G2P files sit next to its own two.
  ///
  /// Flutter does not include asset subdirectories recursively, so declare
  /// each one in the app's `pubspec.yaml`. Each file is copied into app
  /// storage on install, so the bundle takes space twice. On desktop the copy
  /// loads each file into memory first.
  TtsInstallationBuilder fromAsset(String directory) {
    _base = TtsAssetBase(directory);
    _knownSizes = null;
    _catalogVariant = null;
    _hfRepo = null;
    return this;
  }

  /// Absolute directory on disk holding the bundle, laid out as for
  /// [fromAsset]. The files are used where they are, not copied, so the app
  /// must be allowed to read them; uninstalling the model leaves them there.
  TtsInstallationBuilder fromFile(String directory) {
    _base = TtsFileBase(directory);
    _knownSizes = null;
    _catalogVariant = null;
    _hfRepo = null;
    return this;
  }

  /// Native bundled resources, one per manifest file, each named
  /// `<type>__<file>` — e.g. `matcha__config.json` — because a bundled
  /// resource name is flat. Android reads them from `assets/models/` in the
  /// APK and copies each into app storage once; iOS reads them in place from
  /// the app bundle. Android and iOS only.
  TtsInstallationBuilder fromBundled() {
    _base = const TtsBundledBase();
    _knownSizes = null;
    _catalogVariant = null;
    _hfRepo = null;
    return this;
  }

  /// Set the TTS model family ([TtsModelType]) this install represents.
  ///
  /// Required — determines the manifest of files fetched from the base
  /// source, and carried on the installed [TtsModelSpec] so a single
  /// generic backend can select the right runtime profile.
  TtsInstallationBuilder ofType(TtsModelType ttsModelType) {
    _ttsModelType = ttsModelType;
    return this;
  }

  /// Override the installed spec's name. Defaults to [ttsModelType]'s name.
  TtsInstallationBuilder named(String name) {
    _name = name;
    return this;
  }

  /// Progress of the whole bundle, 0 to 100, by bytes across its files.
  ///
  /// Before the first download the size of each file is read: a network file
  /// with one HEAD request (all at once, with the download's token), a file
  /// already installed or passed with [fromFile] from disk. Files installed
  /// already count from the start. An asset or bundled file has no size
  /// before its copy; when a size is unknown, every file counts the same, and
  /// each file's own progress still moves continuously. Values only rise, and
  /// a successful install ends with 100.
  TtsInstallationBuilder withProgress(void Function(int overallPercent) cb) {
    _onProgress = cb;
    return this;
  }

  /// Set cancellation token for this installation.
  TtsInstallationBuilder withCancelToken(CancelToken cancelToken) {
    _cancelToken = cancelToken;
    return this;
  }

  /// Execute the installation and automatically set as active TTS model.
  ///
  /// Returns [TtsInstallation] with details about the installed model.
  ///
  /// Throws:
  /// - [UnsupportedError] on web, and for [fromBundled] off Android/iOS
  /// - [StateError] if the base source or [ofType] was not configured, and,
  ///   before the download, when a [fromCatalog] file would replace one
  ///   another model reads (one of another slot or role, or an active voice
  ///   of its type that the 2.8 path installed); and after the download when
  ///   the voice it replaces did not close in time (see below)
  /// - [UnsupportedError] or [ArgumentError] for a [fromCatalog] variant that
  ///   cannot be installed here (see [fromCatalog])
  /// - [ModelValidationException] if a [fromCatalog] file is not its size
  ///   once installed (the first such file is then deleted with its
  ///   record, unless an active model reads it)
  /// - [Exception] naming every missing file, if a local bundle is incomplete
  /// - [DownloadCancelledException] if cancelled via cancelToken
  /// - [Exception] on installation failure
  /// - for [fromHuggingFace], before anything downloads: [StateError] when no
  ///   TTS backend that resolves repos is registered, none resolves the
  ///   repo, or the resolution names no voice type; [ArgumentError] when its
  ///   files are not a whole bundle of that type, or a type given with
  ///   [ofType] is not the resolved one; [UnsupportedError] when no build of
  ///   the repo runs on this platform
  ///
  /// Over the active voice of its type, the new one is installed first, in
  /// its own directory, made active, and the old one is removed after it.
  /// The synthesizer `getActiveTts` built from the old one, the handle the
  /// app holds included, is closed first: a running synthesis ends first,
  /// and `getActiveTts` waits until then. When that close does not end in
  /// time, [install] throws [StateError]: the new one is installed but not
  /// active, and calling [install] again makes it active without a download.
  ///
  /// Note: This method is idempotent - a bundle file already installed from
  /// the same place is skipped and the spec is just (re-)set as active. A file
  /// installed from somewhere else is installed again from the new base, and
  /// core's earlier copy of it is deleted once the new bundle is active (or
  /// at the next start).
  ///
  /// With [activate] false the files are installed as usual, but the model
  /// does not become the active voice: the active one stays as it was, and
  /// the returned installation's `installationId` is what
  /// `FlutterEdgeAi.activateTts` takes later. An install with [activate]
  /// false that would replace a file the active voice reads throws a
  /// [StateError].
  Future<TtsInstallation> install({bool activate = true}) async {
    if (kIsWeb) {
      throw UnsupportedError(
        'On-device TTS is not supported on web, so a TTS model cannot be '
        'installed there.',
      );
    }
    _cancelToken?.throwIfCancelled();

    // The builder's sources, or what a Hugging Face repo resolves to: never
    // written back, so a retry, or another setter, starts from the builder.
    var base = _base;
    var ttsType = _ttsModelType;
    var knownSizes = _knownSizes;
    var catalogVariant = _catalogVariant;
    List<({String installFilename, String url, int? sizeBytes})>? resolved;
    ModelRuntimeDefaults? runtime;
    if (_hfRepo case final repo?) {
      final (model: r, :variant) = await resolveSpeechRepo(
        repo,
        type: ModelManagementType.tts,
        token: _hfToken,
        cancelToken: _cancelToken,
        install: 'fromNetwork(baseUrl).ofType(…)',
      );
      final family = r.family;
      if (family is! TtsModelType) {
        throw StateError(
          'The Hugging Face resolver for "$repo" named no voice type '
          '(${family ?? 'none'}): install it with fromNetwork and ofType.',
        );
      }
      if (_ttsModelType case final asked? when asked != family) {
        throw ArgumentError.value(
          asked,
          'ofType',
          '"$repo" is a ${family.name} bundle; it cannot be installed as '
              '${asked.name}',
        );
      }
      if (variant is TtsVariant) {
        sayResolvedVariant(repo, variant);
        // As fromCatalog sets it.
        base = TtsNetworkBase(variant.baseUrl, token: _hfToken);
        catalogVariant = variant;
        knownSizes = {
          for (final file in variant.files)
            file.installFilename: file.sizeBytes,
        };
        ttsType = variant.type;
      } else {
        resolved = [
          for (final f
              in r.files ??
                  [
                    ResolvedHfFile(
                      name: r.file,
                      url: r.url,
                      sha256: r.sha256,
                      sizeBytes: r.sizeBytes,
                    ),
                  ])
            (installFilename: f.name, url: f.url, sizeBytes: f.sizeBytes),
        ];
        for (final f in resolved) {
          FileNameUtils.validatePortableFileNameSegment(f.installFilename);
        }
        _checkListedFiles('"$repo"', family, resolved);
        knownSizes = {
          for (final f in resolved)
            if (f.sizeBytes case final size?) f.installFilename: size,
        };
        ttsType = family;
      }
      runtime = r.runtime;
    }
    if (base == null && resolved == null) {
      throw StateError(
        'Base source required. Use fromNetwork, fromAsset, fromFile, '
        'fromBundled or fromHuggingFace.',
      );
    }
    final ttsModelType = ttsType;
    if (ttsModelType == null) {
      throw StateError(
        'ofType(TtsModelType) is required, e.g. ofType(TtsModelType.matcha).',
      );
    }
    if (base is TtsBundledBase &&
        defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      throw UnsupportedError(
        'fromBundled() is available on Android and iOS only; use fromAsset or '
        'fromFile on ${defaultTargetPlatform.name}.',
      );
    }

    final variant = catalogVariant;
    String? catalogToken;
    if (variant != null) {
      // Its own rules first: a variant with no file is an ArgumentError here,
      // before the generic check refuses it as an UnsupportedError.
      _checkCatalogFiles(variant);
      checkCatalogVariant(variant);
      catalogToken = switch (base) {
        TtsNetworkBase(:final token) => token,
        // fromCatalog sets a network base; every other base drops the variant.
        _ => throw StateError('fromCatalog without its network base'),
      };
      // Its files are for its own type's runtime profile.
      if (ttsModelType != variant.type) {
        throw ArgumentError.value(
          ttsModelType,
          'ofType',
          '${variant.id} is a ${variant.type.name} bundle; it cannot be '
              'installed as ${ttsModelType.name}',
        );
      }
    }

    // A catalog variant installs exactly its own files, from the URLs it
    // lists (the registry owns the list); every other base installs the
    // type's bundle ([TtsModelType.manifest]).
    final spec = resolved != null
        ? TtsModelSpec(
            name: _name ?? ttsModelType.name,
            sources: [
              for (final f in resolved)
                ModelSource.network(f.url, authToken: _hfToken),
            ],
            ttsModelType: ttsModelType,
          )
        : variant != null
        ? TtsModelSpec(
            name: _name ?? ttsModelType.name,
            sources: [
              for (final f in variant.files)
                ModelSource.network(f.url, authToken: catalogToken),
            ],
            ttsModelType: ttsModelType,
          )
        : TtsModelSpec.fromManifest(
            name: _name ?? ttsModelType.name,
            ttsModelType: ttsModelType,
            sourceFor: (fn) => ttsModelType.sourceFor(fn, base!),
          );

    if (base != null && resolved == null) {
      await _requireLocalFiles(base, spec.files);
    }

    // NOTE: install-time legacy-file adoption (renaming an on-disk
    // pre-1.5.1-namespacing plain file onto the namespaced identity) was
    // removed here — a bundle basename can be unique within the TTS catalog
    // yet still collide with a plain file left behind by an STT/embedding
    // install (e.g. Qwen3's `tokenizer.json`), and adoption has no way to
    // verify the on-disk file actually belongs to this model (no size/hash
    // check available). A manifest file that is not already installed is
    // downloaded fresh (never adopted from a legacy plain file);
    // already-installed files are still skipped (see install_rule.dart). The
    // safe migration path for genuinely-legacy TTS installs is restore-time,
    // in MobileModelManager._migrateLegacyCompanionForRestore.
    final files = spec.files;
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final sizes = knownSizes;
    final expected = {
      if (sizes != null)
        for (final file in spec.files)
          if (sizes[file.prefsKey] case final size?)
            file.filename: FileExpectation.checked(size: size),
    };
    // Read before the install takes the voice of this type out of service.
    final activeBefore = activeModelsOf(manager);
    BundleProgress? progress;
    final perFile = [
      if (_onProgress != null)
        for (var i = 0; i < files.length; i++)
          (int percent) => progress?.report(i, percent),
    ];
    // Install storage v2 keeps the active voice until the new bundle is
    // published: each bundle is an installation of its own.
    final v2Draft = await installThroughV2(
      spec,
      catalog: variant,
      expected: expected,
      active: activeBefore,
      activates: activate,
      cancelToken: _cancelToken,
      beforeInstalling: (ready) async {
        await keepingActiveModelV2(spec, activate: activate);
        progress = await startBundleProgressOf(
          _onProgress,
          files,
          ready: ready,
          known: knownSizes,
          cancelToken: _cancelToken,
          bundle: spec.name,
        );
      },
      progress: perFile,
    );
    CopyRelease? release;
    if (v2Draft == null &&
        // Refused before anything changes: the clear uninstalls this model's
        // install storage v2 installation, if any.
        !await prepareLegacyInstall(
          spec,
          check: () async => refuseReplacingActive(
            keepingActiveModel(
              spec,
              await planInstall(files),
              activate: activate,
            ),
            expected,
            activeBefore,
          ),
        )) {
      final steps = await planInstall(files);
      progress = await startBundleProgress(
        _onProgress,
        steps,
        known: knownSizes,
        cancelToken: _cancelToken,
        bundle: spec.name,
      );
      release = await installPlanned(
        steps,
        modelType: repo.ModelType.tts,
        cancelToken: _cancelToken,
        progress: perFile,
        // Files are replaced one by one, so a switch that fails halfway would
        // leave the active voice made of two bundles, and a restart would
        // restore that mix. Take the voice of this type out of service first;
        // it is activated again only once the whole bundle is in place, and a
        // retry of install() finishes the job.
        beforeInstalling: () async {
          final active = manager.activeTtsModel;
          if (active is TtsModelSpec && active.ttsModelType == ttsModelType) {
            await manager.clearActiveTtsIdentity();
          }
        },
        onFileDone: (i) => progress?.report(i, 100),
      );
      _cancelToken?.throwIfCancelled();
      await verifyInstalledFiles(spec, expected, active: activeBefore);
      // On the 2.8 path a cancel stops it before it is made active; a v2
      // install is complete once published.
      _cancelToken?.throwIfCancelled();
    }

    // AUTO-SET as active TTS model (even if already installed).
    await activateReplacing(
      manager,
      spec,
      draft: v2Draft,
      activate: activate,
      release: release,
    );
    progress?.complete();

    edgeAiLog(
      '✅ TTS model installed${activate ? ' and set as active' : ''}: '
      '${spec.name}',
    );

    return withInstallationId(
      TtsInstallation(spec: spec, runtime: runtime),
      spec,
      draft: v2Draft,
    );
  }

  /// Refuses, before the installer takes the active voice out of service, a
  /// catalog variant whose files cannot all be installed or would not load:
  /// none; one without every file of its type's [TtsModelType.manifest]
  /// (the files its runtime profile reads; a variant may list more); one
  /// listed twice (names that differ only by case are one file on macOS and
  /// Windows); or an install name that is not its URL's file name (core
  /// keeps a TTS file under that name, namespaced by the type).
  void _checkCatalogFiles(TtsVariant variant) =>
      _checkListedFiles(variant.id, variant.type, [
        for (final f in variant.files)
          (
            installFilename: f.installFilename,
            url: f.url,
            sizeBytes: f.sizeBytes,
          ),
      ], argument: variant);

  /// [_checkCatalogFiles] for any list of files, [label] naming where they
  /// came from (a variant, a Hugging Face repo).
  void _checkListedFiles(
    String label,
    TtsModelType type,
    List<({String installFilename, String url, int? sizeBytes})> files, {
    Object? argument,
  }) {
    final listed = [for (final f in files) f.installFilename];
    String urlName(String url) => TtsBundleFile.fromSource(
      ModelSource.network(url),
      modelId: type.name,
    ).prefsKey;

    final elsewhere = [
      for (final f in files)
        if (f.installFilename.isEmpty || urlName(f.url) != f.installFilename)
          f.installFilename,
    ];
    final missing = [
      if (listed.isNotEmpty)
        for (final name in type.manifest)
          if (!listed.contains(name)) name,
    ];
    final twice = {
      for (final name in listed)
        if (listed.where((n) => n.toLowerCase() == name.toLowerCase()).length >
            1)
          name,
    };
    final problems = [
      if (listed.isEmpty) 'lists no file',
      if (missing.isNotEmpty)
        'does not list ${missing.join(', ')}, which every '
            '${type.name} bundle holds',
      if (elsewhere.isNotEmpty)
        'installs ${elsewhere.join(', ')} under another name than its '
            "URL's file name",
      if (twice.isNotEmpty) 'lists ${twice.join(', ')} more than once',
    ];
    if (problems.isNotEmpty) {
      throw ArgumentError.value(
        argument ?? label,
        argument == null ? 'repo' : 'variant',
        '$label ${problems.join('; ')}',
      );
    }
  }

  /// Fails before any file is recorded when a local bundle is incomplete,
  /// naming every missing file rather than the first one the install loop
  /// would stop at, so a failed install never leaves the active voice half
  /// replaced.
  Future<void> _requireLocalFiles(
    TtsBundleBase base,
    List<ModelFile> files,
  ) async {
    final fs = ServiceRegistry.instance.fileSystemService;
    final List<String> missing;
    switch (base) {
      case TtsFileBase():
        missing = [
          for (final file in files)
            if (file.source case FileSource(:final path))
              if (!await fs.fileExists(path)) path,
        ];
      case TtsAssetBase():
        final assets = await listAppAssets();
        missing = [
          for (final file in files)
            if (file.source case AssetSource(:final normalizedPath))
              if (!assets.contains(normalizedPath)) normalizedPath,
        ];
      case TtsBundledBase():
        // A bundled resource is only found by resolving it; on Android that
        // is the copy out of the APK, which the install then reuses.
        missing = [];
        for (final file in files) {
          if (file.source case BundledSource(:final resourceName)) {
            try {
              await fs.getBundledResourcePath(resourceName);
            } on Exception catch (e) {
              missing.add(
                '$resourceName (${e is PlatformException ? e.message : e})',
              );
            }
          }
        }
      case TtsNetworkBase():
        return;
    }
    if (missing.isEmpty) return;
    throw Exception(
      'TTS bundle is incomplete: ${missing.length} of ${files.length} files '
      'not found:\n  ${missing.join('\n  ')}',
    );
  }
}

/// Result of TTS model installation.
class TtsInstallation {
  final TtsModelSpec spec;

  /// Overridable runtime defaults from the source the model was installed
  /// from, to pass as `FlutterEdgeAi.getActiveTts(defaults:)`: those a
  /// Hugging Face resolution names ([TtsInstallationBuilder.fromHuggingFace]),
  /// else null (a catalog variant's are on its `runtimeDefaults`). Not
  /// persisted.
  final ModelRuntimeDefaults? runtime;

  TtsInstallation({required this.spec, this.runtime});

  /// Model ID (bundle name).
  String get modelId => spec.name;

  /// Its installation's id: what `FlutterEdgeAi.listInstallations` lists it
  /// under, and what the activations and uninstalls by id take. For a model
  /// with no installation of its own (installed with `fromFile` or
  /// `fromBundled`, or on the web), the id of its main file's entry there,
  /// which is not made active by it.
  String get installationId => installationIdOfResult(this, spec);
}
