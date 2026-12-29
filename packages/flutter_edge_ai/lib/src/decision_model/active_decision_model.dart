// The active decision model, built once and cached, for the mobile, desktop
// and web shells alike (design 12.1, 14.3).

import 'dart:typed_data';

import 'package:flutter_edge_ai/src/api/installations.dart'
    show currentInstallationId, installationOfRole, installationStateOf;
import 'package:flutter_edge_ai/src/domain/model_source.dart' show FileSource;
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/model_management/installation_state.dart';
import 'package:flutter_edge_ai/src/model_management/lease_of_spec.dart';
import 'package:flutter_edge_ai/src/registry/multi_model_engine.dart'
    show MultiModelEngine;
import 'package:flutter_edge_ai/src/model_management/utils/local_file.dart'
    show appFileLocationNow;
import 'package:flutter_edge_ai/src/model_management/utils/read_location.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart'
    show specOfManifest;
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_provider.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/no_active_model_error.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/lifecycle/slot_model_cache.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/load_file_paths.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show PinnedInstallation, noteLoadedBy, pinForLoad, selectProvider;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';

/// What a cached decision model was built for: another key closes it and
/// builds again.
typedef DecisionCacheKey = ({
  String installationId,
  String provider,
  PreferredBackend? preferredBackend,
});

/// A shell's decision model cache.
SlotModelCache<DecisionModel, DecisionCacheKey> newDecisionModelCache() =>
    SlotModelCache(
      close: closeDecisionModel,
      addCloseListener: (model, listener) => model.addCloseListener(listener),
      isRetired: isDecisionModelRetired,
    );

/// The 12.1 refusal of a spec no registered provider claims.
String noDecisionProviderMessage(String name) =>
    'No decision model provider handles $name; add one to '
    'FlutterEdgeAi.initialize(decisionModels: …), e.g. '
    'MediaPipeDecisionModelProvider from flutter_edge_ai_mediapipe.';

/// The provider that runs [spec] and what it says [spec] can do here,
/// asked before any byte of an install and at every load: [StateError]
/// when no provider claims it (or its catalog's is missing, 13.2), and the
/// provider's own `DeciderUnsupportedException` when it cannot run here.
///
/// At a load ([forLoad]) the pin is read as every role's load reads it: a
/// manifest that cannot be read refuses the load.
Future<(DecisionModelProvider, DecisionModelDescription)> describeDecisionModel(
  DecisionModelSpec spec, {
  bool forLoad = false,
  PinnedInstallation? pinned,
}) async {
  final registry = DecisionModelRegistry.instance;
  final provider =
      selectProvider(
        claiming: registry.claiming(spec),
        registered: registry.registered,
        pinned:
            pinned ??
            (forLoad
                ? await pinForLoad(spec)
                : await ServiceRegistry.maybeInstance?.v2Storage?.pinOf(spec)),
        nameOf: (p) => p.name,
        displayName: spec.name,
      ) ??
      (throw StateError(noDecisionProviderMessage(spec.name)));
  return (provider, provider.describe(spec));
}

/// The active decision model of [manager], from [cache] or built by its
/// provider. [read] reads a file's bytes on this platform; [urls] makes the
/// URLs of one load's files where they need making (the web).
Future<DecisionModel> obtainActiveDecisionModel(
  SlotModelCache<DecisionModel, DecisionCacheKey> cache,
  ModelFileManager manager, {
  required PreferredBackend? preferredBackend,
  required Future<Uint8List> Function(String path) read,
  FileUrls? Function()? urls,
}) => cache.obtain(() async {
  // Again after every wait: the active model may have changed.
  final active = activeDecisionModelOf(manager);
  if (active is! DecisionModelSpec) {
    throw NoActiveModelError(
      'No active decision model set. Use FlutterEdgeAi.installDecisionModel() '
      'first.',
    );
  }
  final (:key, :files, :build) = await decisionModelBuildOf(
    active,
    manager,
    preferredBackend: preferredBackend,
    read: read,
    urls: urls,
    onBuilt: (model, provider) {
      retireDecisionModelThrough(model, () => cache.closeIfCurrent(model));
      noteLoadedBy(active, provider);
    },
  );
  return (key: key, files: files, label: active.name, build: build);
});

/// How the decision model of installed [spec] is built: the provider that
/// runs it (asked again, its pin read as at every load), its installation's
/// files, and the build itself, which the caller runs; [onBuilt] sees the
/// model it built. Shared by the active model and
/// `FlutterEdgeAi.openDecisionModel`, which passes the [installationId] it
/// was asked for and asks for a provider whose models can be open side by
/// side ([multiModel]: one that implements `MultiModelEngine`, as
/// `openModel` asks of an engine). The URLs a build makes ([urls]) are
/// freed when its model closes, or when the build fails.
Future<
  ({
    DecisionCacheKey key,
    Set<String> files,
    Future<DecisionModel> Function() build,
  })
>
decisionModelBuildOf(
  DecisionModelSpec spec,
  ModelFileManager manager, {
  required PreferredBackend? preferredBackend,
  required Future<Uint8List> Function(String path) read,
  FileUrls? Function()? urls,
  void Function(DecisionModel model, DecisionModelProvider provider)? onBuilt,
  String? installationId,
  bool multiModel = false,
}) async {
  final (provider, description) = await describeDecisionModel(
    spec,
    forLoad: true,
  );
  if (multiModel && provider is! MultiModelEngine) {
    throw UnsupportedError(
      'FlutterEdgeAi.openDecisionModel: the ${provider.name} provider does '
      'not support several open models (it does not implement '
      'MultiModelEngine). Use FlutterEdgeAi.getActiveDecisionModel() for '
      'this model.',
    );
  }
  final paths = await modelFilePathsForLoad(manager, spec);
  final modelPath = paths?[PreferencesKeys.decisionModelFile];
  if (modelPath == null) {
    // A file a newer version of the app installed: say so, not that it is
    // missing.
    await refuseForeignRecords(spec.files, operation: 'load');
    throw StateError(
      'The decision model ${spec.name} is not installed whole any more (a '
      'file of it is missing): install it again.',
    );
  }
  final id = installationId ?? await currentInstallationId(spec);
  final file = spec.files.single;
  // What URLs this load makes are freed when its model closes.
  final fileUrls = urls?.call();
  final files = InstallationFiles(
    installationId: id,
    paths: {file.filename: modelPath},
    read: read,
    url: fileUrls?.resolve,
  );
  return (
    key: (
      installationId: id,
      provider: provider.name,
      preferredBackend: preferredBackend,
    ),
    files: {file.filename},
    build: () async {
      final DecisionModel model;
      try {
        model = await provider.createModel(
          spec,
          files,
          RuntimeConfig(
            maxTokens: description.maxInputTokens,
            modelPath: modelPath,
            preferredBackend: preferredBackend,
          ),
        );
      } catch (_) {
        fileUrls?.release();
        rethrow;
      }
      if (fileUrls != null) model.addCloseListener(fileUrls.release);
      onBuilt?.call(model, provider);
      return model;
    },
  );
}

/// A decision model of the decision installation [installationId] that the
/// caller owns: built on every call, never cached, and holding a lease on
/// its files until it closes, so their uninstall is refused meanwhile. A
/// failed build holds nothing.
Future<DecisionModel> openDecisionModelOf(
  String installationId, {
  required PreferredBackend? preferredBackend,
}) async {
  const call = 'openDecisionModel';
  final found = await installationOfRole(
    installationId,
    ModelManagementType.decision,
    call: call,
  );
  final DecisionModelSpec spec;
  final manager = FlutterEdgeAiPlugin.instance.modelManager;
  if (found.manifest case final manifest?) {
    // As activation reads it: a manifest trimmed of its file is damaged.
    final state = installationStateOf(manifest);
    if (state != InstallationState.installed) {
      throw StateError(
        '${manifest.displayName} (installation $installationId) is '
        '${state.name}, so it is not opened: install it again.',
      );
    }
    spec = specOfManifest(manifest) as DecisionModelSpec;
  } else {
    final record = found.record!;
    // The active model's own spec names it as it was installed (its
    // catalog variant included); any other record by its file.
    final active = activeDecisionModelOf(manager);
    final asActive =
        active is DecisionModelSpec &&
            active.files.any((f) => f.filename == record.id)
        ? active
        : null;
    spec = DecisionModelSpec(
      name: asActive?.name ?? FileNameUtils.getBaseName(record.id),
      variantId: asActive?.variantId,
      catalogName: asActive?.catalogName,
      files: [
        DecisionModelFile(
          // A file the app picked, where it is now (an iOS app update moves
          // the data container its recorded path is in).
          source: switch (record.source) {
            FileSource(:final path) => FileSource(
              await appFileLocationNow(path),
            ),
            final other => other,
          },
          filename: record.id,
        ),
      ],
    );
  }
  return buildUnderLease(
    spec,
    holder: 'FlutterEdgeAi.$call',
    installationId: installationId,
    build: () async {
      final (key: _, files: _, :build) = await decisionModelBuildOf(
        spec,
        manager,
        preferredBackend: preferredBackend,
        read: readLocation,
        urls: locationUrls,
        installationId: installationId,
        multiModel: true,
      );
      return build();
    },
    addCloseListener: (model, listener) => model.addCloseListener(listener),
    isClosed: (model) => model.isClosed,
    close: closeDecisionModel,
  );
}
