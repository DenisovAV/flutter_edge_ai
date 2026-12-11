import 'package:meta/meta.dart' show internal;
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/registry/embedding_backend_provider.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show EmbeddingModelSpec;

/// Holds embedding backends registered via `FlutterEdgeAi.initialize`.
/// Same probe-chain selection as `EngineRegistry`.
class EmbeddingRegistry {
  EmbeddingRegistry._();
  static final EmbeddingRegistry instance = EmbeddingRegistry._();

  final _registered = <EmbeddingBackendProvider>[];

  void registerAll(List<EmbeddingBackendProvider> backends) {
    for (final b in backends) {
      if (!_registered.contains(b)) _registered.add(b);
    }
  }

  /// Every provider that claims [spec], best first (descending priority,
  /// then registration order): what `selectProvider` chooses from, the
  /// first of them unless the installation is pinned to a catalog.
  @internal
  List<EmbeddingBackendProvider> claiming(EmbeddingModelSpec spec) {
    final matches = <EmbeddingBackendProvider>[];
    for (final b in _registered) {
      final bool claims;
      try {
        claims = b.canHandle(spec);
      } catch (e, st) {
        Error.throwWithStackTrace(
          StateError(
            '${b.name} failed in canHandle for '
            '${spec.files.first.filename}: $e',
          ),
          st,
        );
      }
      if (claims) matches.add(b);
    }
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
        '[flutter_edge_ai] Ambiguous embedding backend: '
        '${indexed.map((e) => e.$2.name).join(", ")} all handle this spec at '
        'priority ${indexed[0].$2.priority}; "${indexed[0].$2.name}" (first '
        'registered) runs it unless its installation is pinned to a catalog.',
      );
    }
    return [for (final (_, provider) in indexed) provider];
  }

  /// The backend that runs [spec]: the highest [EmbeddingBackendProvider
  /// .priority] among those whose `canHandle` claims it, the first registered
  /// on a tie; null when none does. A `canHandle` that throws is a
  /// [StateError] naming that backend, with its error and stack.
  EmbeddingBackendProvider? findFor(EmbeddingModelSpec spec) =>
      claiming(spec).firstOrNull;

  List<EmbeddingBackendProvider> get registered =>
      List.unmodifiable(_registered);

  bool get hasAny => _registered.isNotEmpty;

  void reset() => _registered.clear();
}
