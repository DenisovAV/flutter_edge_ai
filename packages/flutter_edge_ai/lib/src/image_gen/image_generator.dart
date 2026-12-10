// The imageGen role's runtime (design 12.3): an ImageGenerator a provider
// builds from an image generation model's files.

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ImageGenModelSpec;
import 'package:meta/meta.dart' show experimental;

/// A loaded image generation model (design 12.3), from
/// `FlutterEdgeAi.getActiveImageGenerator`.
@experimental
abstract base class ImageGenerator {
  ImageGenerator();

  /// The model's spec.
  ImageGenModelSpec get spec;

  /// Where it runs.
  PreferredBackend get activeBackend;

  bool get isClosed;

  /// [listener] runs once when the generator closes.
  void addCloseListener(VoidCallback listener);

  /// Closes the generator; idempotent.
  Future<void> close();
}
