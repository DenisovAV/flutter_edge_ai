// The models this connector runs, from the project's model registry
// (model_registry/ in the repository): every file pinned to a Hugging Face
// commit and checked against its bytes. The data is generated into
// generated/mediapipe_catalog.g.dart; this file holds its types.

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';

import 'catalog_host_web.dart'
    if (dart.library.ffi) 'catalog_host_io.dart'
    as host;

part 'generated/mediapipe_catalog.g.dart';

/// The native hosts this connector's image embedder has run on: Android and
/// iOS on arm64 and macOS on Apple silicon. The web runs it too. Google's
/// runtime also has Linux and Windows builds; nothing has run there, so the
/// connector refuses them by name rather than claim them.
const mediaPipeEmbedderAbis = {'android_arm64', 'ios_arm64', 'macos_arm64'};

/// Replaces the host [MediaPipeEmbedderVariant.backendsHere] and the backend's
/// host check see: an `Abi` name such as `linux_x64`, or null for the web.
@visibleForTesting
String? Function()? debugMediaPipeCatalogHost;

/// This process's host as the catalog names it; null on the web.
String? get mediaPipeCatalogHost =>
    (debugMediaPipeCatalogHost ?? () => host.catalogHostAbi)();

/// The macOS version Google's vision dylib is built for (its `minos`).
const mediaPipeMinMacOsMajor = 15;

/// Replaces the macOS major version the backend's check sees; null = not
/// macOS.
@visibleForTesting
int? Function()? debugMediaPipeMacOsMajor;

/// This process's macOS major version; null off macOS (the web included).
int? get mediaPipeMacOsMajor =>
    (debugMediaPipeMacOsMajor ?? () => host.catalogHostMacOsMajor)();

/// Whether the image embedder has run on this host.
bool get mediaPipeEmbedderRunsHere {
  final abi = mediaPipeCatalogHost;
  return abi == null || mediaPipeEmbedderAbis.contains(abi);
}

/// A catalog of this connector's models.
final class MediaPipeCatalog extends ModelCatalog {
  const MediaPipeCatalog._(this.name, this.models);

  @override
  final String name;

  @override
  final List<CatalogModel> models;
}

/// An image embedding model Google's Image Embedder runs.
final class MediaPipeEmbedderModel extends CatalogModel {
  const MediaPipeEmbedderModel._({
    required this.id,
    required this.displayName,
    required this.family,
    required this.license,
    required this.licenseUrl,
    required this.variants,
  });

  @override
  final String id;

  @override
  final String displayName;

  @override
  final String family;

  @override
  String get archClass => 'encoder';

  @override
  final String license;

  @override
  final String licenseUrl;

  @override
  final List<MediaPipeEmbedderVariant> variants;
}

/// One file of a [MediaPipeEmbedderModel]: a `.tflite` image embedder, which
/// carries its own preprocessing and needs no tokenizer.
final class MediaPipeEmbedderVariant extends EmbedderVariant {
  const MediaPipeEmbedderVariant._({
    required this.id,
    required this.modelId,
    required this.model,
    required this.ragProfileId,
    required this.dimension,
    required this.modalities,
    this.imageRagProfileId,
    // The registry's generator sets it for a withheld embedder; none is yet.
    // ignore: unused_element_parameter
    this._withheld = const {},
  });

  final Set<PreferredBackend> _withheld;

  @override
  final String id;

  @override
  final String modelId;

  @override
  String get catalogName => 'flutter_edge_ai_mediapipe';

  @override
  final ModelArtifact model;

  @override
  ModelArtifact? get tokenizer => null;

  @override
  final String ragProfileId;

  @override
  final String? imageRagProfileId;

  @override
  final int dimension;

  /// Null: an image model has no token bound.
  @override
  int? get maxInputTokens => null;

  @override
  final Set<EmbeddingModality> modalities;

  /// The CPU on the hosts it has run on ([mediaPipeEmbedderAbis] and the
  /// web), nothing elsewhere. An explicit `gpu` request is refused by name
  /// when the model loads: it has not been measured against the CPU on any
  /// of them.
  @override
  Set<PreferredBackend> get backendsHere => mediaPipeEmbedderRunsHere
      ? const {PreferredBackend.cpu}.difference(_withheld)
      : const {};
}
