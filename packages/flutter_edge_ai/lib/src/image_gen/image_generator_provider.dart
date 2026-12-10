import 'package:flutter_edge_ai/src/image_gen/image_generator.dart';
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ImageGenModelSpec;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:meta/meta.dart' show experimental;

/// Builds [ImageGenerator]s, registered through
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

  /// The generator of [spec], read from [files]: core's files, read only
  /// while the generator is open; open a large checkpoint by
  /// `files.path(name)`, not `readBytes`, which loads the whole file. [files]
  /// carries no roles: each file's is in `spec.files` (`role`, null when
  /// the provider detects it), in the order core gives the files.
  ///
  /// The generator implements `runGeneration` (its task's `progress` a
  /// single-subscription stream, its `result` ending with
  /// `ImageGenCancelledException` once its `cancel` has stopped it) and
  /// `closeModel`; core queues generations, applies the defaults, and owns
  /// `close`.
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  );
}
