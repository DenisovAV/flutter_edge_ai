import 'package:flutter_edge_ai/src/api/bundle_progress.dart';
import 'package:flutter_edge_ai/src/model_management/image_gen_slot.dart'
    show requireImageGenSlot;
import 'package:flutter_edge_ai/src/catalog/model_catalog.dart'
    show ImageGenVariant;
import 'package:flutter_edge_ai/src/api/install_expectations.dart';
import 'package:flutter_edge_ai/src/api/installations.dart'
    show installationIdOfResult, withInstallationId;
import 'package:flutter_edge_ai/src/api/v2_route.dart';
import 'package:flutter_edge_ai/src/image_gen/active_image_generator.dart'
    show imageGeneratorProviderFor;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/model_management/types/model_file_role.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:meta/meta.dart' show experimental;

/// Installs an image generator, from
/// `FlutterEdgeAi.installImageGenerator()`. Each `from…` call adds one file
/// of the model, in the order the provider gets them:
///
/// ```dart
/// await FlutterEdgeAi.installImageGenerator()
///     .fromNetwork(checkpointUrl, role: const ModelFileRole('checkpoint'))
///     .fromNetwork(taesdUrl)
///     .install();
/// ```
///
/// Its files are installed as every role's are: downloads and assets into an
/// installation of its own on Android, iOS and desktop, `fromFile` and
/// `fromBundled` files and every web install by their install records.
@experimental
final class ImageGenInstallationBuilder {
  ImageGenInstallationBuilder();

  final _files = <ImageGenModelFile>[];
  final _expected = <String, FileExpectation>{};

  /// The catalog variant this builder installs ([fromCatalog]).
  ImageGenVariant? _catalogVariant;

  /// Installs a model registry build: every file of [variant], each from its
  /// pinned URL under its install name with its role and size, which is
  /// checked before the model becomes active (not on the web). The
  /// installation is pinned to the variant's catalog: only that catalog's
  /// provider runs it, and [install] throws [StateError] before any byte
  /// when no registered provider of it claims the model, [UnsupportedError]
  /// for a variant whose `backendsHere` is empty. Pass its
  /// `generationDefaults` to `getActiveImageGenerator(defaults:)`. It
  /// replaces the files added before; a later `from…` starts again without
  /// it.
  ///
  /// On the web the pin is not kept: the browser keeps no installation, so
  /// any registered provider that claims the model runs it.
  ImageGenInstallationBuilder fromCatalog(
    ImageGenVariant variant, {
    String? token,
    bool? foreground,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final files = [
      for (final f in variant.files)
        (
          ImageGenModelFile(
            source: ModelSource.network(
              f.url,
              authToken: token,
              foreground: foreground,
            ),
            filename: f.installFilename,
            role: variant.roleOf(f),
            expectedSize: FileExpectation.checked(size: f.sizeBytes).size,
          ),
          FileExpectation.checked(size: f.sizeBytes),
        ),
    ];
    final names = <String>{};
    for (final (file, _) in files) {
      if (!names.add(file.filename)) {
        throw ArgumentError.value(
          variant,
          'variant',
          '${variant.id} lists ${file.filename} twice',
        );
      }
    }
    _files
      ..clear()
      ..addAll([for (final (file, _) in files) file]);
    _expected
      ..clear()
      ..addAll({for (final (file, expected) in files) file.filename: expected});
    _catalogVariant = variant;
    return this;
  }

  void Function(int percent)? _onProgress;
  CancelToken? _cancelToken;

  /// Adds the file at [url], under [filename] when given (its URL's name
  /// otherwise: two files of one name from different places, as a Diffusers
  /// layout has, need one of them renamed). [role] says what it is to the
  /// model, in the provider's terms; null leaves it to the provider.
  /// [expectedSize] (bytes) is checked once it is installed, before the
  /// model becomes active: a file of another size is deleted and [install]
  /// throws [ModelValidationException]. A negative size, or a file name
  /// already added, throws [ArgumentError] here. On the web it is not
  /// checked, as for every role: the browser keeps the file.
  /// [foreground] is `installModel().fromNetwork`'s.
  ImageGenInstallationBuilder fromNetwork(
    String url, {
    String? filename,
    ModelFileRole? role,
    String? token,
    bool? foreground,
    int? expectedSize,
  }) => _add(
    ModelSource.network(url, authToken: token, foreground: foreground),
    filename: filename,
    role: role,
    expectedSize: expectedSize,
  );

  /// Adds the file [file] of the Hugging Face repo [repo] at [revision], as
  /// [fromNetwork].
  ImageGenInstallationBuilder fromHuggingFace(
    String repo, {
    required String file,
    String revision = 'main',
    String? filename,
    ModelFileRole? role,
    String? token,
    bool? foreground,
    int? expectedSize,
  }) {
    if (file.trim().isEmpty) {
      throw ArgumentError.value(file, 'file', 'must be a repo-relative path');
    }
    final encodedPath = file.split('/').map(Uri.encodeComponent).join('/');
    return fromNetwork(
      'https://huggingface.co/$repo/resolve/$revision/$encodedPath',
      filename: filename,
      role: role,
      token: token,
      foreground: foreground,
      expectedSize: expectedSize,
    );
  }

  /// Adds the Flutter asset at [path], under [filename] when given. No size
  /// is checked, as for every role's asset.
  ImageGenInstallationBuilder fromAsset(
    String path, {
    String? filename,
    ModelFileRole? role,
  }) => _add(
    ModelSource.asset(path),
    filename: filename,
    role: role,
    expectedSize: null,
  );

  /// Adds the bundled resource [resourceName] (Android, iOS and the web, as
  /// every role's bundled install): the app's own file, never checked or
  /// deleted by core.
  ImageGenInstallationBuilder fromBundled(
    String resourceName, {
    ModelFileRole? role,
  }) => _add(
    ModelSource.bundled(resourceName),
    filename: null,
    role: role,
    expectedSize: null,
  );

  /// Adds the file the app has at [path], read in place: the app's own file,
  /// never checked or deleted by core.
  ImageGenInstallationBuilder fromFile(String path, {ModelFileRole? role}) =>
      _add(
        ModelSource.file(path),
        filename: null,
        role: role,
        expectedSize: null,
      );

  ImageGenInstallationBuilder _add(
    ModelSource source, {
    required String? filename,
    required ModelFileRole? role,
    required int? expectedSize,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final expected = FileExpectation.checked(size: expectedSize);
    if (filename != null) {
      FileNameUtils.validatePortableFileNameSegment(filename);
    }
    // A catalog variant's files are not mixed with others.
    if (_catalogVariant != null) {
      _catalogVariant = null;
      _files.clear();
      _expected.clear();
    }
    final file = ImageGenModelFile(
      source: source,
      filename: filename,
      role: role,
      expectedSize: expected.size,
    );
    if (_expected.containsKey(file.filename)) {
      throw ArgumentError.value(
        file.filename,
        'source',
        'names a file already added',
      );
    }
    _files.add(file);
    _expected[file.filename] = expected;
    return this;
  }

  /// [onProgress] gets 0 to 100 as the files install.
  ImageGenInstallationBuilder withProgress(
    void Function(int percent) onProgress,
  ) {
    _onProgress = onProgress;
    return this;
  }

  /// [token] stops the install; [install] then throws
  /// `DownloadCancelledException`.
  ImageGenInstallationBuilder withCancelToken(CancelToken token) {
    _cancelToken = token;
    return this;
  }

  /// Installs the model and, unless [activate] is false, makes it the active
  /// image generator (`getActiveImageGenerator`). Its name is its first
  /// file's name without the extension.
  ///
  /// Before any byte: no file added throws [StateError]; no registered
  /// provider that claims the model (on the web, where none runs, too)
  /// throws [StateError] naming `FlutterEdgeAi.initialize(imageGenerators:
  /// …)`. An install over the active model of its slot replaces it, closing
  /// the generator `getActiveImageGenerator` built from it.
  Future<ImageGenInstallation> install({bool activate = true}) async {
    requireImageGenSlot(FlutterEdgeAiPlugin.instance.modelManager);
    _cancelToken?.throwIfCancelled();
    if (_files.isEmpty) {
      throw StateError(
        'No file added: call fromNetwork, fromHuggingFace, fromAsset, '
        'fromBundled or fromFile first.',
      );
    }
    final variant = _catalogVariant;
    if (variant != null) checkCatalogVariant(variant);
    final spec = ImageGenModelSpec(
      name: FileNameUtils.getBaseName(_files.first.filename),
      files: _files,
      variantId: variant?.id,
      catalogName: variant?.catalogName,
    );
    // Probe before any byte (design 12.3): a catalog install by its
    // catalog's own provider (13.2).
    await imageGeneratorProviderFor(
      spec,
      pin: variant == null
          ? null
          : (
              installationId: variant.id,
              pin: (name: variant.catalogName, variant: variant.id),
            ),
    );

    final expected = Map.of(_expected);
    refuseTooLargeForWebCache(expected);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeBefore = activeModelsOf(manager);
    final known = {
      for (final file in spec.files)
        if (_expected[file.filename]?.size case final size?)
          file.prefsKey: size,
    };
    BundleProgress? progress;
    List<void Function(int percent)?> perFileProgress() => [
      for (var i = 0; i < spec.files.length; i++)
        if (_onProgress == null)
          null
        else
          (int percent) => progress?.report(i, percent),
    ];

    CopyRelease? release;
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
      release = await installPlanned(
        steps,
        modelType: repo.ModelType.imageGen,
        cancelToken: _cancelToken,
        progress: perFileProgress(),
        onFileDone: (i) => progress?.report(i, 100),
      );
      _cancelToken?.throwIfCancelled();
      await verifyInstalledFiles(spec, expected, active: activeBefore);
      _cancelToken?.throwIfCancelled();
    }

    await activateReplacing(
      manager,
      spec,
      draft: v2Draft,
      activate: activate,
      release: release,
    );
    progress?.complete();
    edgeAiLog(
      '✅ Image generator installed${activate ? ' and set as active' : ''}: '
      '${spec.name}',
    );
    return withInstallationId(
      ImageGenInstallation._(spec: spec),
      spec,
      draft: v2Draft,
    );
  }
}

/// An installed image generator.
@experimental
final class ImageGenInstallation {
  ImageGenInstallation._({required this.spec});

  /// What was installed.
  final ImageGenModelSpec spec;

  /// The model's name: its first file's name without the extension.
  String get modelId => spec.name;

  /// Its installation's id: what `FlutterEdgeAi.listInstallations` lists it
  /// under, and what `activateImageGenerator` and `uninstallImageGenerator`
  /// take. For a model with no installation of its own (`fromFile`,
  /// `fromBundled`, or on the web), the id of its first file's entry there,
  /// which is not made active by it.
  String get installationId => installationIdOfResult(this, spec);
}
