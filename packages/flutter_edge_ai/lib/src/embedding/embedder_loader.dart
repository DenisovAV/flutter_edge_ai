// The one path every shell (mobile, desktop, web) builds the active embedder
// through (R5 §4.2, §5.5). The shells keep only their platform wiring — the
// manager and cache they own — and call this
// inside `EmbedderCache.serialize`, so resolving paths, deciding on reuse and
// building stay one indivisible step on every platform.

import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show noteLoadedBy, pinForLoad, selectProvider;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart'
    show noActiveEmbedderError;
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart'
    show ModelFileManager;
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/load_file_paths.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show EmbeddingModelSpec;
import 'package:flutter_edge_ai/src/utils/file_names.dart'
    show isSelfContainedEmbeddingFilename;
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

import 'common_embedding_model.dart';
import 'embedder_backend_notice.dart';
import 'embedder_cache.dart';
import 'embedding_exceptions.dart';
import 'embedding_modality.dart';
import 'embedding_model.dart';
import 'embedding_pass.dart' show EmbeddingPassDescriptor;
import 'installed_file_size.dart'
    if (dart.library.js_interop) 'installed_file_size_web.dart';

/// Returns the embedder for [manager]'s active embedding spec — the cached one
/// when it serves the request, else a new one built through the registered
/// backend and recorded in [cache]. Run it inside [EmbedderCache.serialize].
///
/// [supportImage] / [supportAudio] declare the media the caller will send;
/// text is implied whenever the model has a text tower. A rebuild widens them
/// to everything the cached embedder already served (R5 §4.6).
///
/// [verifyInstalled] re-checks that the active spec's files are still
/// installed before building (the mobile shell's long-standing check).
///
/// [entryPoint] is the shell's own `createEmbeddingModel`. A model built here
/// keeps a call to it, with this call's backend and the build's media, as
/// its `replacement`: a decider created from the model takes the embedder
/// core serves in its place when the model is closed, under the cache's
/// reuse rule like any other caller.
///
/// Throws [StateError] when no embedding spec is active or its files cannot be
/// resolved, when no registered backend can run it, or when a backend's
/// `canHandle` throws (naming that backend);
/// [EmbeddingLoadException] when the backend refuses the request or the model
/// fails to load, and when the spec was installed without a tokenizer file
/// and the backend selected now needs one (or fails to say);
/// [EmbedderCloseTimeoutException] when the embedder it replaces is still
/// closing after the cache's bound. A failure before the
/// build (the files gone, no backend, `describe()` refusing) leaves the cached
/// embedder open and cached; a failure of the new pass's load comes after the
/// cached embedder was closed.
Future<EmbeddingModel> loadActiveEmbedder({
  required ModelFileManager manager,
  required EmbedderCache cache,
  required PreferredBackend? preferredBackend,
  required bool supportImage,
  required bool supportAudio,
  required Future<EmbeddingModel> Function({
    PreferredBackend? preferredBackend,
    bool supportImage,
    bool supportAudio,
  })
  entryPoint,
  bool verifyInstalled = false,
}) async {
  final active = manager.activeEmbeddingModel;
  if (active == null) throw noActiveEmbedderError();
  if (active is! EmbeddingModelSpec) {
    throw StateError(
      'The active embedding slot holds a ${active.runtimeType}, not an '
      'EmbeddingModelSpec.',
    );
  }

  // §4.2 step 1: paths. A self-contained spec has no tokenizer, and its
  // tokenizerPath is null — never the model path.
  final paths = await modelFilePathsForLoad(manager, active);
  // What the cache records the embedder was built from: each installed name
  // and the path it opened. uninstallModel matches a file by its name (a
  // reinstall of the same name from elsewhere changes the path, not the
  // name), and tells an alias of another file by the path.
  final files = {
    for (final file in active.files) file.filename: ?paths?[file.prefsKey],
  };
  if (paths == null || paths.isEmpty) {
    // A file a newer version of the app installed: say so, not that it
    // is missing.
    await refuseForeignRecords(active.files, operation: 'load');
    throw StateError(
      'The files of the active embedding model (${active.name}) were not '
      'found. Install it with `FlutterEdgeAi.installEmbedder()` first.',
    );
  }
  final modelPath =
      paths[PreferencesKeys.embeddingModelFile] ??
      (throw StateError(
        'Could not find the model path of the active embedding model '
        '(${active.name}).',
      ));
  final tokenizerPath = active.isSelfContained
      ? null
      : (paths[PreferencesKeys.embeddingTokenizerFile] ??
            (throw StateError(
              'Could not find the tokenizer path of the active embedding '
              'model (${active.name}).',
            )));
  edgeAiLog(
    'Using active embedding model: $modelPath'
    '${tokenizerPath == null ? '' : ', tokenizer: $tokenizerPath'}',
  );

  final backends = EmbeddingRegistry.instance;
  final backend = selectProvider(
    claiming: backends.claiming(active),
    registered: backends.registered,
    pinned: await pinForLoad(active),
    nameOf: (b) => b.name,
    displayName: active.name,
  );
  if (backend == null) {
    throw StateError(
      backends.hasAny
          ? 'No registered embedding backend can run '
                '${active.files.first.filename}. Registered backends: '
                '${backends.registered.map((b) => b.name).join(', ')}.'
                '${reservedNameNote(active.files.first.filename)}'
                '${_noTokenizerFileNote(active)}'
          : switch (_noTokenizerFileNote(active)) {
              '' =>
                'No embedding backend registered. Add '
                    'flutter_edge_ai_litertlm to pubspec.yaml and pass '
                    'LiteRtEmbeddingBackend() in embeddingBackends: of '
                    'FlutterEdgeAi.initialize(...).',
              final note =>
                'No embedding backend registered.$note Pass it in '
                    'embeddingBackends: of FlutterEdgeAi.initialize(...).',
            },
    );
  }
  // A spec installed without a tokenizer file: the backend selected now must
  // still read it without one (another backend, registered later at a higher
  // priority, may claim the file but need a tokenizer).
  if (_installedWithoutTokenizerFile(active)) {
    final bool needsOne;
    try {
      needsOne = backend.needsTokenizerFile(active);
    } catch (e, st) {
      Error.throwWithStackTrace(
        EmbeddingLoadException(
          '${backend.name} failed to say whether '
          '${active.files.first.filename} needs a tokenizer file: $e',
          engine: backend.name,
          cause: e,
        ),
        st,
      );
    }
    if (needsOne) {
      throw EmbeddingLoadException(
        '${active.files.first.filename} is installed without a tokenizer file, '
        'and ${backend.name}, the registered backend that would load it, '
        'needs one. Register the backend it was installed for, or install it '
        'again with its tokenizer.',
        engine: backend.name,
      );
    }
  }
  final honoured = await _asLoadFailure(
    backend.name,
    'could not resolve accelerator capabilities for',
    modelPath,
    () async =>
        Set<PreferredBackend>.unmodifiable(backend.honouredBackends(active)),
  );
  final reportsPlacement = honoured.contains(PreferredBackend.gpu);
  // Preserve the existing native/web ignored-request notices for legacy
  // providers. Accelerator-aware providers report any actual fallback below.
  if (!reportsPlacement) {
    if (kIsWeb) {
      noticeWebEmbedderBackendIgnored(preferredBackend);
    } else if (preferredBackend != null &&
        !honoured.contains(preferredBackend)) {
      noticeEmbedderBackendIgnored(preferredBackend);
    }
  }

  final cached = cache.params;
  final sameModel =
      cached != null &&
      cached.modelPath == modelPath &&
      cached.tokenizerPath == tokenizerPath;
  // Both the reserved NPU identity and actual NPU placement require an
  // explicit NPU request. Automatic selection must not depend on a warm NPU
  // cache; an NPU-only bundle gets the same preflight refusal as a cold load.
  final nonNpu =
      sameModel &&
      cached.activeBackend != PreferredBackend.npu &&
      cache.model?.activeBackend != PreferredBackend.npu;
  final automaticReuse = preferredBackend == null && nonNpu;
  // Remember a successful fallback for its originating request. Do not turn
  // an unrelated CPU load into a reason to skip the first GPU attempt.
  final sameRequestReuse =
      preferredBackend != null &&
      preferredBackend != PreferredBackend.npu &&
      nonNpu &&
      cache.requestedBackend == preferredBackend;
  final key = preferredBackend == PreferredBackend.npu
      ? PreferredBackend.npu
      : automaticReuse || sameRequestReuse
      ? cached.activeBackend
      : reportsPlacement && preferredBackend == PreferredBackend.gpu
      ? PreferredBackend.gpu
      : PreferredBackend.cpu;
  // Automatic media widening preserves a non-NPU accelerator already chosen.
  // An explicit request that needs a new model tries that request again.
  final buildBackend = automaticReuse ? cached.activeBackend : preferredBackend;

  // Steps 2–3: the cache decides — reuse, or what to build (widened media) —
  // and, for a build, the backend describes the pass BEFORE the cached
  // embedder is closed. A request the backend refuses (media an engine has no
  // tower for, a model it cannot run) therefore costs the app nothing: the
  // cached embedder stays and keeps serving what it served. A refusal only
  // the pass's load() can make (a `.litertlm` bundle with no tower for a
  // declared medium, read from the bundle itself) still costs a reload — by
  // then the cached embedder is closed.
  final requested = ActiveEmbedderParams(
    modelPath: modelPath,
    tokenizerPath: tokenizerPath,
    preferredBackend: key,
    normalizeBackend: false,
    media: {
      if (supportImage) EmbeddingModality.image,
      if (supportAudio) EmbeddingModality.audio,
    },
  );
  EmbeddingPassDescriptor<Object>? described;
  final decision = await cache.reuseOrInvalidate(
    requested,
    label: active.name,
    allowReuse:
        preferredBackend != null ||
        cache.model?.activeBackend != PreferredBackend.npu,
    prepare: (build) async {
      if (verifyInstalled && !await manager.isModelInstalled(active)) {
        // A newer version of the app's file: say so, not that it is gone.
        await refuseForeignRecords(active.files, operation: 'load');
        throw StateError(
          'The active embedding model (${active.name}) is no longer '
          'installed. Install it again with `FlutterEdgeAi.installEmbedder()`.',
        );
      }
      final config = RuntimeConfig(
        maxTokens: 0,
        modelPath: build.modelPath,
        tokenizerPath: build.tokenizerPath,
        preferredBackend: buildBackend,
        supportImage: build.media.contains(EmbeddingModality.image),
        supportAudio: build.media.contains(EmbeddingModality.audio),
      );
      described = await _asLoadFailure(
        backend.name,
        'could not describe a pass for',
        build.modelPath,
        () => backend.describe(active, config),
      );
    },
  );
  final reused = decision.reuse;
  if (reused != null) {
    cache.addFiles(reused, files);
    if (!reportsPlacement) {
      noticeEmbedderNpuNotApplied(preferredBackend, reused.activeBackend);
    }
    return reused;
  }
  final build = decision.build;
  // The new embedder's names: the request's, over the closed one's when it
  // opened the same paths, so the current spec's paths win.
  final buildFiles = {...decision.carriedFiles, ...files};
  final descriptor =
      described ??
      (throw StateError(
        'The embedder cache decided a build it never let the '
        'loader prepare.',
      ));

  try {
    // Step 4: core builds, hosts and checks the pass.
    // A pass whose load fails is closed behind the error; the cache holds
    // the next build until that close has ended (never two engines).
    final EmbeddingModel model = await CommonEmbeddingModel.start(
      descriptor,
      declaredMedia: build.media,
      requireReportedBackend: reportsPlacement,
      label: modelPath,
      installedFiles: [
        for (final file in active.files)
          (
            name: file.filename,
            bytes: switch (paths[file.prefsKey]) {
              final path? => await installedFileSize(path),
              null => null,
            },
          ),
      ],
      replacement: () => entryPoint(
        preferredBackend: preferredBackend,
        supportImage: build.media.contains(EmbeddingModality.image),
        supportAudio: build.media.contains(EmbeddingModality.audio),
      ),
      onFailedLoadCleanup: (cleanup) =>
          cache.trackFailedLoadCleanup(cleanup, build, files: buildFiles),
    );
    noteLoadedBy(active, backend);

    // Core owns the lifecycle: the cache tracks the model, forgets it when it
    // closes (identity-guarded) and records what it was built from.
    final recorded = reportsPlacement && key != PreferredBackend.npu
        ? ActiveEmbedderParams(
            modelPath: build.modelPath,
            tokenizerPath: build.tokenizerPath,
            preferredBackend: model.activeBackend,
            normalizeBackend: false,
            media: build.media,
          )
        : build;
    await cache.adopt(
      model,
      recorded,
      requestedBackend: preferredBackend,
      files: buildFiles,
    );
    // Warn when a new fallback is established, once for this loaded model.
    // Legacy providers retain their existing debug-only notice.
    if (reportsPlacement) {
      noticeEmbedderBackendFallback(preferredBackend, model.activeBackend);
    } else {
      noticeEmbedderNpuNotApplied(preferredBackend, model.activeBackend);
    }
    return model;
  } catch (_) {
    // FIX #170: leave no bookkeeping behind, so a retry is a fresh decision
    // rather than a replay of this failure.
    cache.invalidate();
    rethrow;
  }
}

/// Runs a backend's [step]; anything it throws other than an
/// `EmbeddingLoadException` reaches the app as one — as `getActiveEmbedder`
/// documents — with the original error as its cause and its stack kept.
Future<T> _asLoadFailure<T>(
  String engine,
  String doing,
  String label,
  Future<T> Function() step,
) async {
  try {
    return await step();
  } on EmbeddingLoadException {
    rethrow;
  } catch (e, st) {
    Error.throwWithStackTrace(
      EmbeddingLoadException(
        '$engine $doing $label: $e',
        engine: engine,
        cause: e,
      ),
      st,
    );
  }
}

/// For a spec that is not a container and has no tokenizer file — one the
/// backend that loaded it at install said needs none — what the no-backend
/// error adds; empty for any other spec.
String _noTokenizerFileNote(EmbeddingModelSpec spec) {
  if (!_installedWithoutTokenizerFile(spec)) return '';
  final filename = spec.files.first.filename;
  return ' $filename is installed without a tokenizer file: it needs the '
      'embedding backend it was installed for, the one that reads it without '
      'one.';
}

/// A spec that is not a container and has no tokenizer file: one the backend
/// that loaded it at install said needs none.
bool _installedWithoutTokenizerFile(EmbeddingModelSpec spec) =>
    spec.isSelfContained &&
    !isSelfContainedEmbeddingFilename(spec.files.first.filename);

/// Said when an embedder no backend claims has a name the MediaPipe
/// connector reserves (design 12.4): `flutter_edge_ai_litertlm` declines such
/// a name, which is the connector's to run.
String reservedNameNote(String filename) => filename.startsWith('mediapipe-')
    ? ' Names starting "mediapipe-" are reserved for the MediaPipe '
          "connector's own files, which only its provider runs."
    : '';
