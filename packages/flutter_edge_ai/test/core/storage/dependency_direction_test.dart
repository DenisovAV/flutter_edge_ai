// Design 5 rule: install storage depends only on its ports. Nothing in the
// engine, the manifests or the ports imports shared_preferences, dart:io,
// dart:js_interop, package:flutter/services.dart, background_downloader or
// web_stored_bytes.dart; the implementations live in lib/src/infrastructure.
//
// Run: flutter test test/core/storage/dependency_direction_test.dart

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  const forbidden = [
    'package:shared_preferences/',
    'dart:io',
    'dart:js_interop',
    'package:flutter/services.dart',
    'package:background_downloader/',
    'web_stored_bytes.dart',
    'infrastructure/',
  ];
  final files = [
    'lib/src/model_management/install_storage.dart',
    'lib/src/model_management/installation_id.dart',
    'lib/src/model_management/installation_manifest.dart',
    'lib/src/model_management/lifecycle_lane.dart',
    'lib/src/model_management/manifest_builders.dart',
    ...Directory(
      'lib/src/model_management/storage',
    ).listSync().whereType<File>().map((f) => f.path),
  ];

  for (final path in files) {
    test('$path imports none of the platform libraries', () {
      final imports = File(path).readAsLinesSync().where(
        (l) => l.startsWith('import ') || l.startsWith('export '),
      );
      for (final line in imports) {
        for (final bad in forbidden) {
          expect(line, isNot(contains(bad)), reason: '$path: $line');
        }
      }
    });
  }
}
