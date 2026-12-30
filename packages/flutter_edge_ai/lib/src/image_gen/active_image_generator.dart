// The active image generator, built once and cached, for the mobile,
// desktop and web shells alike (design 12.3, 14.5).

import 'package:flutter/foundation.dart' show kIsWeb;

import 'dart:typed_data';

import 'package:flutter_edge_ai/src/api/installations.dart'
    show currentInstallationId;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/no_active_model_error.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/image_gen/image_generation.dart'
    show ImageGenConfig;
import 'package:flutter_edge_ai/src/image_gen/image_generator.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_provider.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/lifecycle/slot_model_cache.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/image_gen_slot.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/load_file_paths.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show PinnedInstallation, noteLoadedBy, pinForLoad, selectProvider;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';

/// What a cached image generator was built for: another key closes it and
/// builds again.
typedef ImageGeneratorCacheKey = ({
  String installationId,

  /// Every file's name, location and role: a companion file installed again
  /// from elsewhere is another generator, though the installation id of a
  /// model installed by records follows its first file only.
  String files,
  String provider,
  PreferredBackend? preferredBackend,
  ImageGenConfig defaults,
});

/// A shell's image generator cache.
SlotModelCache<ImageGenerator, ImageGeneratorCacheKey>
newImageGeneratorCache() => SlotModelCache(
  close: closeImageGenerator,
  addCloseListener: (generator, listener) =>
      generator.addCloseListener(listener),
  isRetired: isImageGeneratorRetired,
);

/// The refusal of a spec no registered provider claims (design 12.3, as
/// 12.1's for decision models).
String noImageGeneratorMessage(String name) =>
    'No image generator provider handles $name here; add the engine '
    "package's ImageGeneratorProvider to "
    'FlutterEdgeAi.initialize(imageGenerators: …).';

/// The provider that runs [spec], asked before any byte of an install and
/// at every load: [StateError] when no provider claims it (or its catalog's
/// is missing, 13.2). At a load ([forLoad]) the pin is read as every
/// role's load reads it: a manifest that cannot be read refuses the load.
Future<ImageGeneratorProvider> imageGeneratorProviderFor(
  ImageGenModelSpec spec, {
  bool forLoad = false,
  PinnedInstallation? pinned,
}) async {
  final pin =
      pinned ??
      (forLoad
          ? await pinForLoad(spec)
          : await ServiceRegistry.maybeInstance?.v2Storage?.pinOf(spec));
  final registry = ImageGeneratorRegistry.instance;
  return selectProvider<ImageGeneratorProvider>(
        claiming: registry.claiming(spec),
        registered: registry.registered,
        pinned: pin,
        nameOf: (p) => p.name,
        displayName: spec.name,
      ) ??
      (throw StateError(noImageGeneratorMessage(spec.name)));
}

/// The active image generator of [manager], from [cache] or built by its
/// provider. [read] reads a file's bytes on this platform.
Future<ImageGenerator> obtainActiveImageGenerator(
  SlotModelCache<ImageGenerator, ImageGeneratorCacheKey> cache,
  ModelFileManager manager, {
  required PreferredBackend? preferredBackend,
  required ImageGenConfig defaults,
  required Future<Uint8List> Function(String path) read,
  FileUrls Function()? urls,
}) => cache.obtain(() async {
  // Again after every wait: the active model may have changed.
  final active = activeImageGenModelOf(manager);
  if (active is! ImageGenModelSpec) {
    throw NoActiveModelError(
      'No active image generator set. Use '
      'FlutterEdgeAi.installImageGenerator() first.',
    );
  }
  final provider = await imageGeneratorProviderFor(active, forLoad: true);
  final byKey = await modelFilePathsForLoad(manager, active);
  final paths = <String, String>{};
  for (final file in active.files) {
    final path = byKey?[file.prefsKey];
    if (path == null) {
      // A file a newer version of the app installed: say so, not that it
      // is missing.
      await refuseForeignRecords(active.files, operation: 'load');
      throw StateError(
        'The active image generator ${active.name} is not installed whole '
        'any more (${file.filename} is missing): install it again.',
      );
    }
    paths[file.filename] = path;
  }
  final installationId = await currentInstallationId(active);
  // On the web a location is the file's name (opfs://), the same for its
  // bytes installed again: when its record was written tells them apart.
  final written = <String, String?>{
    if (kIsWeb)
      for (final f in active.files)
        f.filename: (await ServiceRegistry.instance.modelRepository.loadModel(
          f.filename,
        ))?.installedAt.toIso8601String(),
  };
  // What URLs this load makes are freed when its generator closes.
  final fileUrls = urls?.call();
  final files = InstallationFiles(
    installationId: installationId,
    paths: paths,
    read: read,
    url: fileUrls?.resolve,
  );
  return (
    key: (
      installationId: installationId,
      files: [
        for (final f in active.files)
          '${f.filename}|${paths[f.filename]}|${written[f.filename]}|'
              '${f.role?.name}',
      ].join('\n'),
      provider: provider.name,
      preferredBackend: preferredBackend,
      defaults: defaults,
    ),
    files: paths.keys.toSet(),
    label: active.name,
    build: () async {
      final ImageGenerator generator;
      try {
        generator = await provider.createModel(
          active,
          files,
          RuntimeConfig(
            maxTokens: 0,
            modelPath: paths[active.files.first.filename]!,
            preferredBackend: preferredBackend,
          ),
        );
      } catch (_) {
        fileUrls?.release();
        rethrow;
      }
      if (fileUrls != null) generator.addCloseListener(fileUrls.release);
      setImageGeneratorDefaults(generator, defaults);
      noteLoadedBy(active, provider);
      return generator;
    },
  );
});
