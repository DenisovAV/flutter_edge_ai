import 'package:flutter_edge_ai/src/model_management/decision_slot.dart'
    show requireDecisionSlot;
import 'package:flutter_edge_ai/src/api/bundle_progress.dart';
import 'package:flutter_edge_ai/src/catalog/model_catalog.dart'
    show DecisionVariant;
import 'package:flutter_edge_ai/src/api/install_expectations.dart';
import 'package:flutter_edge_ai/src/api/installations.dart'
    show installationIdOfResult, withInstallationId;
import 'package:flutter_edge_ai/src/api/v2_route.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show catalogPinOf;
import 'package:flutter_edge_ai/src/decision_model/active_decision_model.dart'
    show describeDecisionModel;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:meta/meta.dart' show experimental;

/// Installs a decision model, from
/// `FlutterEdgeAi.installDecisionModel()`:
///
/// ```dart
/// await FlutterEdgeAi.installDecisionModel()
///     .fromNetwork(url, expectedSize: 123)
///     .install();
/// ```
///
/// Its files are installed as every role's are: a download or an asset into
/// an installation of its own on Android, iOS and desktop, a `fromFile` or
/// `fromBundled` file and every web install by its install record.
@experimental
final class DecisionInstallationBuilder {
  DecisionInstallationBuilder();

  ModelSource? _source;
  String? _filename;
  FileExpectation _expected = const FileExpectation();

  /// The catalog variant this builder installs ([fromCatalog]).
  DecisionVariant? _catalogVariant;

  /// Installs a model registry build: its pinned URL, the name its file is
  /// installed under and its size, which is checked before the model
  /// becomes active (not on the web). The installation is pinned to the
  /// variant's catalog: only that catalog's provider runs it, whatever
  /// other registered provider claims the model first. Before any byte,
  /// [install] throws [StateError] when that provider is not registered or
  /// declines the model, its `DeciderUnsupportedException` when it cannot
  /// run the model here, [UnsupportedError] for a variant whose
  /// `backendsHere` is empty, [ArgumentError] for one that breaks the
  /// catalog's rules, and on the web [UnsupportedError] for a file over
  /// 2 GiB unless the app uses `WebStorageMode.streaming`. Pass its
  /// `runtimeDefaults` to `getActiveDecisionModel(defaults:)` or
  /// `openDecisionModel(defaults:)`, which read their `preferredBackend`. [foreground] is
  /// `installModel().fromNetwork`'s (Android: a foreground service, which
  /// needs `POST_NOTIFICATIONS` to show its notification). Any later source
  /// setter clears it.
  ///
  /// On the web the pin is not kept: the web keeps no installation
  /// manifest, where the pin lives, so the highest-priority registered
  /// provider that claims the model runs it.
  DecisionInstallationBuilder fromCatalog(
    DecisionVariant variant, {
    String? token,
    bool? foreground,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final expected = FileExpectation.checked(size: variant.model.sizeBytes);
    _source = ModelSource.network(
      variant.model.url,
      authToken: token,
      foreground: foreground,
    );
    _filename = variant.model.installFilename;
    _expected = expected;
    _catalogVariant = variant;
    return this;
  }

  void Function(int percent)? _onProgress;
  CancelToken? _cancelToken;

  /// The file at [url]. [expectedSize] (bytes) is checked once it is
  /// installed, before the model becomes active: a file of another size is
  /// deleted and [install] throws [ModelValidationException]. A negative size
  /// throws [ArgumentError] here. On the web it is not checked, as for every
  /// role: the browser keeps the file. [foreground] is
  /// `installModel().fromNetwork`'s.
  DecisionInstallationBuilder fromNetwork(
    String url, {
    String? token,
    bool? foreground,
    int? expectedSize,
  }) => _from(
    ModelSource.network(url, authToken: token, foreground: foreground),
    expectedSize: expectedSize,
  );

  /// The file [file] of the Hugging Face repo [repo] at [revision], as
  /// [fromNetwork].
  DecisionInstallationBuilder fromHuggingFace(
    String repo, {
    required String file,
    String revision = 'main',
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
      token: token,
      foreground: foreground,
      expectedSize: expectedSize,
    );
  }

  /// The Flutter asset at [path]. No size is checked, as for every role's
  /// asset.
  DecisionInstallationBuilder fromAsset(String path) =>
      _from(ModelSource.asset(path), expectedSize: null);

  /// The bundled resource [resourceName] (Android, iOS and the web, as
  /// every role's bundled install; on desktop use [fromAsset] or
  /// [fromFile]): the app's own file, never checked or deleted by core.
  DecisionInstallationBuilder fromBundled(String resourceName) =>
      _from(ModelSource.bundled(resourceName), expectedSize: null);

  /// The file the app has at [path], read in place: the app's own file,
  /// never checked or deleted by core, as every role's.
  DecisionInstallationBuilder fromFile(String path) =>
      _from(ModelSource.file(path), expectedSize: null);

  DecisionInstallationBuilder _from(
    ModelSource source, {
    required int? expectedSize,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final expected = FileExpectation.checked(size: expectedSize);
    _source = source;
    _filename = null;
    _expected = expected;
    _catalogVariant = null;
    return this;
  }

  /// [onProgress] gets 0 to 100 as the file installs.
  DecisionInstallationBuilder withProgress(
    void Function(int percent) onProgress,
  ) {
    _onProgress = onProgress;
    return this;
  }

  /// [token] stops the install; [install] then throws
  /// `DownloadCancelledException`.
  DecisionInstallationBuilder withCancelToken(CancelToken token) {
    _cancelToken = token;
    return this;
  }

  /// Installs the model and, unless [activate] is false, makes it the active
  /// decision model (`getActiveDecisionModel`).
  ///
  /// Before any byte: no source set throws [StateError]; no registered
  /// provider that claims the model throws [StateError] naming
  /// `FlutterEdgeAi.initialize(decisionModels: …)`; a provider that cannot
  /// run it here throws its `DeciderUnsupportedException`. An install over
  /// the active model of its slot replaces it, closing the model
  /// `getActiveDecisionModel` built from it and its deciders.
  Future<DecisionInstallation> install({bool activate = true}) async {
    requireDecisionSlot(FlutterEdgeAiPlugin.instance.modelManager);
    _cancelToken?.throwIfCancelled();
    final source =
        _source ??
        (throw StateError(
          'No source set: call fromNetwork, fromHuggingFace, fromAsset, '
          'fromBundled or fromFile first.',
        ));
    final variant = _catalogVariant;
    if (variant != null) checkCatalogVariant(variant);
    final file = DecisionModelFile(
      source: source,
      filename: _filename,
      expectedSize: _expected.size,
    );
    final spec = DecisionModelSpec(
      name: FileNameUtils.getBaseName(file.filename),
      files: [file],
      variantId: variant?.id,
      catalogName: variant?.catalogName,
    );
    // Before any byte: a catalog install's own provider decides first, as
    // for every role, then the provider that will run it probes it.
    if (variant != null) refuseWithoutCatalogProvider(spec, variant);
    await describeDecisionModel(
      spec,
      pinned: variant == null ? null : catalogPinOf(variant),
    );

    final expected = {file.filename: _expected};
    refuseTooLargeForWebCache(expected);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeBefore = activeModelsOf(manager);
    final known = {file.prefsKey: ?_expected.size};
    BundleProgress? progress;
    List<void Function(int percent)?> perFileProgress() => [
      if (_onProgress == null)
        null
      else
        (int percent) => progress?.report(0, percent),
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
        modelType: repo.ModelType.decision,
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
      '✅ Decision model installed${activate ? ' and set as active' : ''}: '
      '${spec.name}',
    );
    return withInstallationId(
      DecisionInstallation._(spec: spec),
      spec,
      draft: v2Draft,
    );
  }
}

/// An installed decision model.
@experimental
final class DecisionInstallation {
  DecisionInstallation._({required this.spec});

  /// What was installed.
  final DecisionModelSpec spec;

  /// The model's name: its file's name without the extension.
  String get modelId => spec.name;

  /// Its installation's id: what `FlutterEdgeAi.listInstallations` lists it
  /// under, and what `activateDecisionModel` and `uninstallDecisionModel`
  /// take. For a model with no installation of its own (`fromFile`,
  /// `fromBundled`, or on the web), the id of its file's entry there, which
  /// is not made active by it.
  String get installationId => installationIdOfResult(this, spec);
}
