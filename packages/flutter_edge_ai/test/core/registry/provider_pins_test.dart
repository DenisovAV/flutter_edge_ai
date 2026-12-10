// S1 (core 2.9.0, design 13): an installation pinned to the provider of
// the catalog it was installed from. The manifest's `catalog` field and
// the one selection every registry call site uses.
//
// Run: flutter test test/core/registry/provider_pins_test.dart

import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../catalog/catalog_fixtures.dart' as fixtures;

final class _Provider {
  _Provider(this.name);
  final String name;
}

final class _CatalogProvider extends _Provider implements ModelCatalogSource {
  _CatalogProvider(super.name, String catalog)
    : modelCatalog = fixtures.TestCatalog(catalog, const []);

  @override
  final ModelCatalog modelCatalog;
}

void main() {
  group('the manifest\'s catalog field', () {
    InstallationManifest manifest({({String name, String variant})? catalog}) =>
        InstallationManifest(
          installationId: 'inference:0123456789abcdef',
          role: 'inference',
          displayName: 'gemma',
          state: InstallationState.installed,
          rev: 1,
          identity: const {'family': 'gemmaIt', 'fileType': 'task'},
          installedAt: DateTime.utc(2026, 12, 10),
          files: const [],
          catalog: catalog,
        );

    test('round-trips, and is absent for an app\'s install', () {
      const pin = (name: 'flutter_edge_ai_litertlm', variant: 'gemma/cpu');
      final read = classifyManifest(
        'inference:0123456789abcdef',
        manifest(catalog: pin).encode(),
      );
      expect((read as OwnManifest).manifest.catalog, pin);
      expect(manifest().toJson().containsKey('catalog'), isFalse);
    });

    test('of another shape is a manifest this release cannot read', () {
      final json = manifest().toJson()..['catalog'] = {'name': 1};
      expect(
        classifyManifest('inference:0123456789abcdef', jsonEncode(json)),
        isA<CorruptManifest>().having(
          (c) => c.reason,
          'reason',
          'schema 1: catalog',
        ),
      );
    });
  });

  group('selectProvider', () {
    final other = _Provider('Other');
    final own = _CatalogProvider('Own', 'catalog_a');
    const pinned = (
      installationId: 'tts:0123456789abcdef',
      pin: ProviderPin(catalogName: 'catalog_a', variantId: 'tiny/v1'),
    );
    String nameOf(_Provider p) => p.name;

    test('with no pin, the first that claims (as findFor)', () {
      expect(
        selectProvider<_Provider>(
          claiming: [other, own],
          registered: [other, own],
          pinned: null,
          nameOf: nameOf,
          displayName: 'm',
        ),
        same(other),
      );
      expect(
        selectProvider<_Provider>(
          claiming: const [],
          registered: const [],
          pinned: null,
          nameOf: nameOf,
          displayName: 'm',
        ),
        isNull,
      );
    });

    test('with a pin, the catalog\'s own provider, though another claims it '
        'first', () {
      expect(
        selectProvider<_Provider>(
          claiming: [other, own],
          registered: [other, own],
          pinned: pinned,
          nameOf: nameOf,
          displayName: 'm',
        ),
        same(own),
      );
    });

    test('a pin whose catalog\'s provider is not registered is a StateError '
        'naming the catalog and saying so (panel F8 on #977)', () {
      expect(
        () => selectProvider<_Provider>(
          claiming: [other, _CatalogProvider('Else', 'catalog_b')],
          registered: [other, _CatalogProvider('Else', 'catalog_b')],
          pinned: pinned,
          nameOf: nameOf,
          displayName: 'matcha',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('matcha (tts:0123456789abcdef)'),
              contains("catalog_a's catalog (tiny/v1)"),
              contains('which is not registered'),
            ),
          ),
        ),
      );
    });

    test('a pin whose catalog\'s provider is registered but declines the '
        'model says it declines, naming it (panel F8 on #977)', () {
      expect(
        () => selectProvider<_Provider>(
          claiming: [other],
          registered: [other, own],
          pinned: pinned,
          nameOf: nameOf,
          displayName: 'matcha',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains("catalog_a's catalog (tiny/v1)"),
              contains('Own, which declines it'),
            ),
          ),
        ),
      );
    });
  });
}
