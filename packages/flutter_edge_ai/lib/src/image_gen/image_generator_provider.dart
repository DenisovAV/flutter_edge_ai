import 'package:flutter_edge_ai/src/image_gen/image_generator.dart';
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ImageGenModelSpec;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:meta/meta.dart' show experimental;

/// Builds [ImageGenerator]s (design 12.3), registered through
/// `FlutterEdgeAi.initialize(imageGenerators: …)`. The same probe chain as
/// the other roles' providers: the claiming provider of highest [priority]
/// runs a spec, unless its installation is pinned to a catalog's.
@experimental
abstract base class ImageGeneratorProvider {
  const ImageGeneratorProvider();

  /// For messages.
  String get name;

  /// Higher runs first among providers that claim a spec.
  int get priority => 0;

  /// Whether this provider runs [spec]. Asked before any byte of an install.
  bool canHandle(ImageGenModelSpec spec);

  /// The generator of [spec], read from [files] (core's; read them only
  /// while the generator is open), in each file's order and with its
  /// recorded role.
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  );
}
