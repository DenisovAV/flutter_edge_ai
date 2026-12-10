import 'package:meta/meta.dart' show internal;
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/registry/inference_engine_provider.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show InferenceModelSpec;

/// Holds inference engines registered via `FlutterEdgeAi.initialize`.
/// Selection is a probe-chain: the registered engine with the highest
/// [InferenceEngineProvider.priority] whose [InferenceEngineProvider.canHandle]
/// is true wins (first-registered breaks ties). No central file-type map —
/// third-party engines self-select.
class EngineRegistry {
  EngineRegistry._();
  static final EngineRegistry instance = EngineRegistry._();

  final _registered = <InferenceEngineProvider>[];

  void registerAll(List<InferenceEngineProvider> engines) {
    for (final e in engines) {
      if (!_registered.contains(e)) _registered.add(e);
    }
  }

  /// Every provider that claims [spec], best first (descending priority,
  /// then registration order): what `selectProvider` chooses from, the
  /// first of them unless the installation is pinned to a catalog.
  @internal
  List<InferenceEngineProvider> claiming(InferenceModelSpec spec) {
    final matches = _registered.where((e) => e.canHandle(spec)).toList();
    if (matches.isEmpty) return const [];
    // Composite-key sort (Dart's List.sort is NOT stable): descending priority,
    // then ascending original index so first-registered wins on equal priority.
    final indexed = [for (var i = 0; i < matches.length; i++) (i, matches[i])];
    indexed.sort((a, b) {
      final byPriority = b.$2.priority.compareTo(a.$2.priority);
      return byPriority != 0 ? byPriority : a.$1.compareTo(b.$1);
    });
    if (kDebugMode &&
        indexed.length > 1 &&
        indexed[0].$2.priority == indexed[1].$2.priority) {
      edgeAiLog(
        '[flutter_edge_ai] Ambiguous: '
        '${indexed.map((e) => e.$2.name).join(", ")} all handle this spec at '
        'priority ${indexed[0].$2.priority}; "${indexed[0].$2.name}" (first '
        'registered) runs it unless its installation is pinned to a catalog.',
      );
    }
    return [for (final (_, provider) in indexed) provider];
  }

  /// The first of [claiming] (by descending priority, then registration
  /// order), or null when no engine claims [spec].
  InferenceEngineProvider? findFor(InferenceModelSpec spec) =>
      claiming(spec).firstOrNull;

  List<InferenceEngineProvider> get registered =>
      List.unmodifiable(_registered);

  void reset() => _registered.clear();
}
