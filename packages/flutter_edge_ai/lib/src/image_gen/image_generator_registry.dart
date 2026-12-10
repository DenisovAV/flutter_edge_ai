import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_edge_ai/src/image_gen/image_generator_provider.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ImageGenModelSpec;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:meta/meta.dart' show internal;

/// Holds the image generator providers registered via
/// `FlutterEdgeAi.initialize` (design 12.3). Same probe-chain selection as
/// `SttRegistry`.
class ImageGeneratorRegistry {
  ImageGeneratorRegistry._();
  static final ImageGeneratorRegistry instance = ImageGeneratorRegistry._();

  final _registered = <ImageGeneratorProvider>[];

  void registerAll(List<ImageGeneratorProvider> providers) {
    for (final p in providers) {
      if (!_registered.contains(p)) _registered.add(p);
    }
  }

  /// Every provider that claims [spec], best first (descending priority,
  /// then registration order): what `selectProvider` chooses from, the
  /// first of them unless the installation is pinned to a catalog.
  @internal
  List<ImageGeneratorProvider> claiming(ImageGenModelSpec spec) {
    final matches = _registered.where((p) => p.canHandle(spec)).toList();
    if (matches.isEmpty) return const [];
    final indexed = [for (var i = 0; i < matches.length; i++) (i, matches[i])];
    indexed.sort((a, b) {
      final byPriority = b.$2.priority.compareTo(a.$2.priority);
      return byPriority != 0 ? byPriority : a.$1.compareTo(b.$1);
    });
    if (kDebugMode &&
        indexed.length > 1 &&
        indexed[0].$2.priority == indexed[1].$2.priority) {
      edgeAiLog(
        '[flutter_edge_ai] Ambiguous image generator provider: '
        '${indexed.map((e) => e.$2.name).join(", ")} all handle this spec at '
        'priority ${indexed[0].$2.priority}; "${indexed[0].$2.name}" (first '
        'registered) runs it unless its installation is pinned to a catalog.',
      );
    }
    return [for (final (_, provider) in indexed) provider];
  }

  ImageGeneratorProvider? findFor(ImageGenModelSpec spec) =>
      claiming(spec).firstOrNull;

  List<ImageGeneratorProvider> get registered => List.unmodifiable(_registered);

  bool get hasAny => _registered.isNotEmpty;

  void reset() => _registered.clear();
}
