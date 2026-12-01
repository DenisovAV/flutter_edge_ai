import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/active_identity_persistence.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// [ActiveIdentityPersistence] over SharedPreferences, through
/// [ActiveIdentityStore]: 2.8's keys and format.
final class SharedPreferencesActiveIdentityPersistence
    implements ActiveIdentityPersistence {
  const SharedPreferencesActiveIdentityPersistence();

  @override
  Future<Map<String, String>?> read(ActiveIdentityKind kind) async =>
      ActiveIdentityStore.read(await SharedPreferences.getInstance(), kind);

  @override
  Future<void> write(
    ActiveIdentityKind kind,
    Map<String, String> fields,
  ) async => ActiveIdentityStore.write(
    await SharedPreferences.getInstance(),
    kind,
    fields,
  );

  @override
  Future<void> clear(ActiveIdentityKind kind) async =>
      ActiveIdentityStore.clear(await SharedPreferences.getInstance(), kind);
}
