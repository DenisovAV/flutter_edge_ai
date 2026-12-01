import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';

/// Where the active identity of inference, STT and TTS is kept (design 5.1,
/// r17 3.8). An instance port, built by `ServiceRegistry`, so a decorator can
/// be dropped in; the one implementation keeps 2.8's keys and format.
abstract interface class ActiveIdentityPersistence {
  /// The identity of [kind], or null when none is stored.
  Future<Map<String, String>?> read(ActiveIdentityKind kind);

  /// Stores [fields] as the identity of [kind] in one write. Throws when the
  /// write fails.
  Future<void> write(ActiveIdentityKind kind, Map<String, String> fields);

  /// Removes the identity of [kind]. Throws when a removal fails.
  Future<void> clear(ActiveIdentityKind kind);
}
