import 'package:meta/meta.dart' show internal;
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/registry/stt_backend_provider.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show SttModelSpec;

/// Holds STT backends registered via `FlutterEdgeAi.initialize`.
/// Same probe-chain selection as `EmbeddingRegistry`/`EngineRegistry`.
class SttRegistry {
  SttRegistry._();
  static final SttRegistry instance = SttRegistry._();

  final _registered = <SttBackendProvider>[];

  void registerAll(List<SttBackendProvider> backends) {
    for (final b in backends) {
      if (!_registered.contains(b)) _registered.add(b);
    }
  }

  /// Every provider that claims [spec], best first (descending priority,
  /// then registration order): what `selectProvider` chooses from, the
  /// first of them unless the installation is pinned to a catalog.
  @internal
  List<SttBackendProvider> claiming(SttModelSpec spec) {
    final matches = _registered.where((b) => b.canHandle(spec)).toList();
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
        '[flutter_edge_ai] Ambiguous STT backend: '
        '${indexed.map((e) => e.$2.name).join(", ")} all handle this spec at '
        'priority ${indexed[0].$2.priority}; "${indexed[0].$2.name}" (first '
        'registered) runs it unless its installation is pinned to a catalog.',
      );
    }
    return [for (final (_, provider) in indexed) provider];
  }

  SttBackendProvider? findFor(SttModelSpec spec) => claiming(spec).firstOrNull;

  List<SttBackendProvider> get registered => List.unmodifiable(_registered);

  bool get hasAny => _registered.isNotEmpty;

  void reset() => _registered.clear();
}
