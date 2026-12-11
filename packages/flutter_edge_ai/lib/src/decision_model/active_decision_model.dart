// The active decision model, built once and cached, for the mobile, desktop
// and web shells alike (design 12.1, 14.3).

import 'dart:typed_data';

import 'package:flutter_edge_ai/src/api/installations.dart'
    show currentInstallationId;
import 'package:flutter_edge_ai/src/decision_model/decision_model.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_provider.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/lifecycle/slot_model_cache.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show noteLoadedBy, pinForLoad, selectProvider;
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
}) async {
  final registry = DecisionModelRegistry.instance;
  final provider =
      selectProvider(
        claiming: registry.claiming(spec),
        registered: registry.registered,
        pinned: forLoad
            ? await pinForLoad(spec)
            : await ServiceRegistry.maybeInstance?.v2Storage?.pinOf(spec),
        nameOf: (p) => p.name,
        displayName: spec.name,
      ) ??
      (throw StateError(noDecisionProviderMessage(spec.name)));
  return (provider, provider.describe(spec));
}

/// The active decision model of [manager], from [cache] or built by its
/// provider. [read] reads a file's bytes on this platform.
Future<DecisionModel> obtainActiveDecisionModel(
  SlotModelCache<DecisionModel, DecisionCacheKey> cache,
  ModelFileManager manager, {
  required PreferredBackend? preferredBackend,
  required Future<Uint8List> Function(String path) read,
  FileUrls Function()? urls,
}) => cache.obtain(() async {
  // Again after every wait: the active model may have changed.
  final active = activeDecisionModelOf(manager);
  if (active is! DecisionModelSpec) {
    throw StateError(
      'No active decision model set. Use FlutterEdgeAi.installDecisionModel() '
      'first.',
    );
  }
  final (provider, description) = await describeDecisionModel(
    active,
    forLoad: true,
  );
  final paths = await manager.getModelFilePaths(active);
  final modelPath = paths?[PreferencesKeys.decisionModelFile];
  if (modelPath == null) {
    // A file a newer version of the app installed: say so, not that it is
    // missing.
    await refuseForeignRecords(active.files, operation: 'load');
    throw StateError(
      'The active decision model ${active.name} is not installed whole any '
      'more (a file of it is missing): install it again.',
    );
  }
  final installationId = await currentInstallationId(active);
  final file = active.files.single;
  // What URLs this load makes are freed when its model closes.
  final fileUrls = urls?.call();
  final files = InstallationFiles(
    installationId: installationId,
    paths: {file.filename: modelPath},
    read: read,
    url: fileUrls?.resolve,
  );
  return (
    key: (
      installationId: installationId,
      provider: provider.name,
      preferredBackend: preferredBackend,
    ),
    files: {file.filename},
    label: active.name,
    build: () async {
      final DecisionModel model;
      try {
        model = await provider.createModel(
          active,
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
      retireDecisionModelThrough(model, () => cache.closeIfCurrent(model));
      noteLoadedBy(active, provider);
      return model;
    },
  );
});
