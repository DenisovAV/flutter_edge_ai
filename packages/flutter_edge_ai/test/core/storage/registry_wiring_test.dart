// How ServiceRegistry builds install storage (design 5.3): the store follows
// the records — an injected InMemoryModelRepository implies an in-memory
// store, any other injected repository needs its store named — and every
// record write goes through the bookkeeping decorator.
//
// Run: flutter test test/core/storage/registry_wiring_test.dart

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/bookkept_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
  });
  tearDown(ServiceRegistry.reset);

  test('by default: SharedPreferences records and store, bookkept', () async {
    await ServiceRegistry.initialize();
    final registry = ServiceRegistry.instance;
    final records = registry.modelRepository;
    expect(records, isA<BookkeptModelRepository>());
    expect(
      (records as BookkeptModelRepository).inner,
      isA<SharedPreferencesModelRepository>(),
    );
    expect(
      registry.installStorage.store,
      isA<SharedPreferencesInstallStateStore>(),
    );
  });

  test(
    'an injected InMemoryModelRepository implies an in-memory store',
    () async {
      final records = InMemoryModelRepository();
      await ServiceRegistry.initialize(modelRepository: records);
      final registry = ServiceRegistry.instance;
      expect(
        (registry.modelRepository as BookkeptModelRepository).inner,
        same(records),
      );
      expect(registry.installStorage.store, isA<InMemoryInstallStateStore>());
    },
  );

  test('another injected repository needs its store named', () async {
    await expectLater(
      ServiceRegistry.initialize(
        modelRepository: SharedPreferencesModelRepository(),
      ),
      throwsArgumentError,
    );
    final store = InMemoryInstallStateStore();
    await ServiceRegistry.initialize(
      modelRepository: SharedPreferencesModelRepository(),
      installStateStore: store,
    );
    expect(ServiceRegistry.instance.installStorage.store, same(store));
  });
}
