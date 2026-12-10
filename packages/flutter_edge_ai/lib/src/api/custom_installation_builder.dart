import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/api/bundle_progress.dart';
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart'
    show DecisionSlot;
import 'package:flutter_edge_ai/src/api/install_expectations.dart';
import 'package:flutter_edge_ai/src/api/installations.dart'
    show installationIdOfResult, installedCustomSpec, withInstallationId;
import 'package:flutter_edge_ai/src/api/v2_route.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/model_management/lease_of_spec.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:meta/meta.dart' show experimental;

/// Installs a custom model (design 12.2, 14.4): files core downloads,
/// checks and keeps for the app, which no engine of core reads. From
/// `FlutterEdgeAi.installCustomModel(name: …)`; each `from…` call adds one
/// file:
///
/// ```dart
/// final installation = await FlutterEdgeAi.installCustomModel(name: 'yolo')
///     .fromNetwork(modelUrl, expectedSize: 123)
///     .fromNetwork(labelsUrl)
///     .install();
/// final lease = await installation.acquire(holder: 'detector');
/// final interpreter = Interpreter.fromFile(File(lease.path('yolo.tflite')));
/// ```
///
/// Its files are installed as every role's are: downloads and assets into an
/// installation of their own on Android, iOS and desktop, `fromFile` and
/// `fromBundled` files and every web install by their install records.
@experimental
final class CustomInstallationBuilder {
  CustomInstallationBuilder(this.name) {
    checkCustomModelName(name);
  }

  /// The model's name, which keys it.
  final String name;

  final _files = <CustomModelFile>[];
  final _expected = <String, FileExpectation>{};
  void Function(int percent)? _onProgress;
  CancelToken? _cancelToken;

  /// Adds the file at [url], named [filename] (default: the URL's file
  /// name). [expectedSize] (bytes) is checked once it is installed: a file
  /// of another size is deleted and [install] throws
  /// [ModelValidationException]. A negative size, or a file name already
  /// added, throws [ArgumentError] here. On the web it is not checked, as
  /// for every role: the browser keeps the file. [foreground] is
  /// `installModel().fromNetwork`'s.
  CustomInstallationBuilder fromNetwork(
    String url, {
    String? filename,
    String? token,
    bool? foreground,
    int? expectedSize,
  }) => _add(
    ModelSource.network(url, authToken: token, foreground: foreground),
    filename: filename,
    expectedSize: expectedSize,
  );

  /// Adds each of [files] of the Hugging Face repo [repo] at [revision], as
  /// [fromNetwork]; [expectedSizes] by file.
  CustomInstallationBuilder fromHuggingFace(
    String repo, {
    required List<String> files,
    String revision = 'main',
    String? token,
    Map<String, int> expectedSizes = const {},
  }) {
    if (files.isEmpty) {
      throw ArgumentError.value(files, 'files', 'names no file');
    }
    for (final file in files) {
      if (file.trim().isEmpty) {
        throw ArgumentError.value(file, 'files', 'has an empty path');
      }
    }
    for (final file in files) {
      final encodedPath = file.split('/').map(Uri.encodeComponent).join('/');
      fromNetwork(
        'https://huggingface.co/$repo/resolve/$revision/$encodedPath',
        filename: file.split('/').last,
        token: token,
        expectedSize: expectedSizes[file],
      );
    }
    return this;
  }

  /// Adds the Flutter asset at [path], under [filename] when given. No size
  /// is checked, as for every role's asset.
  CustomInstallationBuilder fromAsset(String path, {String? filename}) =>
      _add(ModelSource.asset(path), filename: filename, expectedSize: null);

  /// Adds the bundled resource [resourceName] (Android, iOS and the web, as
  /// every role's bundled install): the app's own file, never checked or
  /// deleted by core.
  CustomInstallationBuilder fromBundled(String resourceName) => _add(
    ModelSource.bundled(resourceName),
    filename: null,
    expectedSize: null,
  );

  /// Adds the file the app has at [path], read in place: the app's own file,
  /// never checked or deleted by core.
  CustomInstallationBuilder fromFile(String path) =>
      _add(ModelSource.file(path), filename: null, expectedSize: null);

  CustomInstallationBuilder _add(
    ModelSource source, {
    required String? filename,
    required int? expectedSize,
  }) {
    // Checked first: a refused value leaves the builder as it was.
    final expected = FileExpectation.checked(size: expectedSize);
    final file = CustomModelFile(
      source: source,
      modelName: name,
      name: filename,
      expectedSize: expected.size,
    );
    if (_expected.containsKey(file.filename)) {
      throw ArgumentError.value(
        file.name,
        'source',
        'names a file already added',
      );
    }
    _files.add(file);
    _expected[file.filename] = expected;
    return this;
  }

  /// [onProgress] gets 0 to 100 as the files install.
  CustomInstallationBuilder withProgress(
    void Function(int percent) onProgress,
  ) {
    _onProgress = onProgress;
    return this;
  }

  /// [token] stops the install; [install] then throws
  /// `DownloadCancelledException`.
  CustomInstallationBuilder withCancelToken(CancelToken token) {
    _cancelToken = token;
    return this;
  }

  /// Installs the model. A model already installed under [name] is
  /// replaced once this one is installed (new first): its files that this
  /// one does not name go. Refused with [StateError] before any byte while
  /// a lease holds that model ([CustomInstallation.acquire]), and when no
  /// file was added.
  Future<CustomInstallation> install() async {
    _requireCoreManager();
    _cancelToken?.throwIfCancelled();
    if (_files.isEmpty) {
      throw StateError(
        'No file added: call fromNetwork, fromHuggingFace, fromAsset, '
        'fromBundled or fromFile first.',
      );
    }
    final spec = CustomModelSpec(name: name, files: _files);
    final before = await installedCustomSpec(name);
    if (before != null) await _refuseLeased(before, 'Installing $name again');
    // An earlier version on the 2.8 path (install records): its files this
    // one does not name go once this one is installed. One install storage
    // v2 holds is replaced by the install itself.
    final beforeInstallation = before == null
        ? null
        : await ServiceRegistry.instance.v2Storage?.installationOf(before);
    final beforeByRecords = before != null && beforeInstallation == null;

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
      expected: expected,
      active: activeBefore,
      activates: false,
      cancelToken: _cancelToken,
      beforeInstalling: (ready) async {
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
        !await prepareLegacyInstall(
          spec,
          check: () async {
            // The installation this install by records replaces: a lease
            // taken on it since refuses before any record is written.
            if (before != null && beforeInstallation != null) {
              await _refuseLeased(before, 'Replacing $name');
            }
            refuseReplacingActive(
              await planInstall(spec.files),
              expected,
              activeBefore,
            );
          },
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
        modelType: repo.ModelType.custom,
        cancelToken: _cancelToken,
        progress: perFileProgress(),
        onFileDone: (i) => progress?.report(i, 100),
      );
      _cancelToken?.throwIfCancelled();
      await verifyInstalledFiles(spec, expected, active: activeBefore);
      _cancelToken?.throwIfCancelled();
    }
    await release?.run(manager, spec);
    if (v2Draft != null) {
      await removeReplacedBy(v2Draft, active: () => activeModelsOf(manager));
    }
    // An earlier installation of the name that this install, by records
    // (`fromFile`, `fromBundled`), does not replace itself: it goes once
    // this one is installed (new first), unless a lease took it meanwhile.
    final replacedId = beforeInstallation;
    if (v2Draft == null && replacedId != null) {
      await ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
        await _refuseLeased(before!, 'Replacing $name');
        await ServiceRegistry.instance.v2Storage!.uninstallInstallation(
          replacedId,
        );
      });
    }
    if (before != null && beforeByRecords) {
      final names = {for (final f in spec.files) f.filename};
      final stale = [
        for (final f in before.files)
          if (!names.contains(f.filename)) f,
      ];
      if (stale.isNotEmpty) {
        await ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
          final old = CustomModelSpec(name: name, files: stale);
          await _refuseLeased(old, 'Replacing $name');
          await manager.deleteModel(old);
        });
      }
    }
    progress?.complete();
    edgeAiLog('✅ Custom model installed: $name');
    return withInstallationId(
      await CustomInstallation._of(spec),
      spec,
      draft: v2Draft,
    );
  }
}

/// Throws [UnsupportedError] for a third-party `ModelFileManager`: the
/// custom role, as the roles added with it, needs core's (which keeps the
/// decision slot too). An install refuses before any byte.
void _requireCoreManager() {
  final manager = FlutterEdgeAiPlugin.instance.modelManager;
  if (manager is! DecisionSlot) {
    throw UnsupportedError(
      "The custom role needs core's model manager; "
      '${manager.runtimeType} has none.',
    );
  }
}

/// Throws [StateError] when a lease holds installed [spec]; [what] names
/// what is refused.
Future<void> _refuseLeased(CustomModelSpec spec, String what) async {
  ModelLeases.refuse(
    installationId: await ServiceRegistry.instance.v2Storage?.installationOf(
      spec,
    ),
    records: [for (final f in spec.files) f.filename],
    what: what,
  );
}

/// The installed custom model [name], or [StateError] ("Model not found").
Future<CustomInstallation> customInstallationNamed(String name) async {
  _requireCoreManager();
  final spec =
      await installedCustomSpec(name) ??
      (throw StateError('Model not found: $name'));
  return CustomInstallation._of(spec);
}

/// Uninstalls the custom model [name]; [StateError] while a lease holds it,
/// and "Model not found" for a name not installed.
Future<void> uninstallCustomModelNamed(String name) async {
  _requireCoreManager();
  // In the lane step that deletes: the model is found, and a lease checked,
  // there (a lease is taken in one too), so neither a reinstall nor a lease
  // comes between them and the delete.
  await ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
    final spec =
        await installedCustomSpec(name) ??
        (throw StateError('Model not found: $name'));
    await _refuseLeased(spec, 'Uninstalling $name');
    await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(spec);
  });
}

/// An installed custom model (design 12.2, 14.4).
@experimental
final class CustomInstallation {
  CustomInstallation._({required this.spec, required Map<String, String> paths})
    : _paths = Map.unmodifiable(paths);

  static Future<CustomInstallation> _of(CustomModelSpec spec) async {
    final byKey =
        await FlutterEdgeAiPlugin.instance.modelManager.getModelFilePaths(
          spec,
        ) ??
        (throw StateError('Model not found: ${spec.name}'));
    return CustomInstallation._(
      spec: spec,
      paths: {for (final f in spec.files) f.name: byKey[f.prefsKey]!},
    );
  }

  /// What is installed.
  final CustomModelSpec spec;

  final Map<String, String> _paths;

  /// The model's name.
  String get modelId => spec.name;

  /// Its installation's id: what `FlutterEdgeAi.listInstallations` lists it
  /// under. For a model with no installation of its own (`fromFile`,
  /// `fromBundled`, or on the web), the id of its first file's entry there.
  String get installationId => installationIdOfResult(this, spec);

  /// Where its first file is. Natively only ([UnsupportedError] on the
  /// web). Valid while it is installed: an uninstall is not refused by it;
  /// hold a lease ([acquire]) for that.
  String get path => paths[spec.files.first.name]!;

  /// Where each file is, by its name. Natively only, as [path].
  Map<String, String> get paths {
    if (kIsWeb) {
      throw UnsupportedError(
        'A custom model has no file paths on the web: acquire() a lease and '
        'use its url or readBytes.',
      );
    }
    return _paths;
  }

  /// A lease of its files for [holder]: until it is released, the model's
  /// uninstall and the overwrite of its files are refused.
  Future<ModelLease> acquire({String? holder}) =>
      acquireLeaseOf(spec, holder: holder ?? 'the app');
}
