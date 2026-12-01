// Design 5 rule: install storage depends only on its ports. Nothing the
// engine, the manifests or the ports reach, directly or through any import
// of this package, is shared_preferences, dart:io, dart:js_interop,
// package:flutter/services.dart, background_downloader, web_stored_bytes.dart
// or an implementation in lib/src/infrastructure.
//
// Run: flutter test test/core/storage/dependency_direction_test.dart

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _forbidden = [
  'package:shared_preferences/',
  'dart:io',
  'dart:js_interop',
  'package:flutter/services.dart',
  'package:background_downloader/',
];

const _forbiddenFiles = [
  'lib/src/model_management/web_stored_bytes.dart',
  'lib/src/infrastructure/',
];

/// A whole directive, up to its `;`: the configurable alternatives
/// (`import 'a.dart' if (dart.library.io) 'b.dart';`) are URIs too.
final _directive = RegExp(
  r'''^(?:import|export|part)\s+[^;]*;''',
  multiLine: true,
);

/// The quoted strings of a directive: its URI and every alternative.
final _uri = RegExp(r'''['"]([^'"]+)['"]''');

/// Every import, export and part of [file] and of the files of this package
/// it reaches, with the chain that reached each.
Map<String, List<String>> _reach(String file) {
  final chains = <String, List<String>>{
    file: [file],
  };
  final queue = [file];
  while (queue.isNotEmpty) {
    final current = queue.removeLast();
    final source = File(current).readAsStringSync();
    for (final uri in [
      for (final directive in _directive.allMatches(source))
        for (final quoted in _uri.allMatches(directive.group(0)!))
          quoted.group(1)!,
    ]) {
      String? local;
      if (uri.startsWith('package:flutter_edge_ai/')) {
        local = 'lib/${uri.substring('package:flutter_edge_ai/'.length)}';
      } else if (!uri.contains(':')) {
        local = p.normalize(p.join(p.dirname(current), uri));
      }
      final key = local ?? uri;
      if (chains.containsKey(key)) continue;
      chains[key] = [...chains[current]!, key];
      if (local != null && File(local).existsSync()) queue.add(local);
    }
  }
  return chains;
}

void main() {
  final roots = [
    'lib/src/model_management/install_storage.dart',
    'lib/src/model_management/installation_id.dart',
    'lib/src/model_management/installation_manifest.dart',
    'lib/src/model_management/lifecycle_lane.dart',
    'lib/src/model_management/manifest_builders.dart',
    ...Directory(
      'lib/src/model_management/storage',
    ).listSync().whereType<File>().map((f) => f.path),
  ];

  for (final root in roots) {
    test('$root reaches none of the platform libraries', () {
      final chains = _reach(root);
      for (final MapEntry(key: reached, value: chain) in chains.entries) {
        for (final bad in _forbidden) {
          expect(reached.startsWith(bad), isFalse, reason: chain.join(' -> '));
        }
        for (final bad in _forbiddenFiles) {
          expect(reached.startsWith(bad), isFalse, reason: chain.join(' -> '));
        }
      }
    });
  }

  test('the walk follows package imports (it reaches model_repository.dart '
      'from install_storage.dart)', () {
    expect(
      _reach('lib/src/model_management/install_storage.dart').keys,
      contains('lib/src/services/model_repository.dart'),
    );
  });

  test('the walk follows every alternative of a configurable import '
      '(item 32)', () {
    final dir = Directory.systemTemp.createTempSync('fea_dep_');
    addTearDown(() => dir.deleteSync(recursive: true));
    File(p.join(dir.path, 'a.dart')).writeAsStringSync(
      "import 'b.dart'\n"
      "    if (dart.library.io) 'c.dart'\n"
      "    if (dart.library.js_interop) 'd.dart';\n"
      "export 'e.dart' if (dart.library.io) 'dart:io';\n",
    );
    for (final name in ['b', 'c', 'd', 'e']) {
      File(p.join(dir.path, '$name.dart')).writeAsStringSync('');
    }
    final reached = _reach(p.join(dir.path, 'a.dart')).keys.toSet();
    for (final name in ['b', 'c', 'd', 'e']) {
      expect(reached, contains(p.join(dir.path, '$name.dart')));
    }
    expect(reached, contains('dart:io'));
  });
}
