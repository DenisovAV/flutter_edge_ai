// The hand-written bindings declare every function of any_shim.h with the
// same parameter count and the same C types, and nothing else.
import 'dart:io';

import 'package:flutter_edge_ai_any/src/ffi/any_shim.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/native_library.dart';

/// C type in the header -> the Dart native type the bindings use.
const _cToDart = {
  'any_shim_status': 'Status',
  'uint32_t': 'Uint32',
  'void': 'Void',
  'void*': 'Pointer<Void>',
  'char*': 'Pointer<Utf8>',
  'char**': 'OutStr',
  'uint64_t': 'Uint64',
  'uintptr_t': 'UintPtr',
  'uint64_t*': 'Pointer<Uint64>',
  'int64_t': 'Int64',
  'int64_t*': 'Pointer<Int64>',
  'int32_t': 'Int32',
  'int32_t*': 'Pointer<Int32>',
  'float*': 'Pointer<Float>',
};

String _norm(String t) =>
    t.replaceAll(RegExp(r'\s+'), ' ').replaceAll(' *', ' *').trim();

Map<String, List<String>> _header() {
  final src = File(
    'native/any_shim/include/any_shim.h',
  ).readAsStringSync().replaceAll(RegExp(r'/\*.*?\*/', dotAll: true), '');
  final out = <String, List<String>>{};
  for (final m in RegExp(
    r'^(any_shim_status|uint32_t|void) (any_shim_\w+)\(([^)]*)\);',
    multiLine: true,
  ).allMatches(src)) {
    final params = m.group(3)!.trim();
    final types = <String>[_cToDart[m.group(1)!]!];
    if (params != 'void') {
      for (final p in params.split(',')) {
        final decl = _norm(p);
        final type = decl
            .substring(0, decl.lastIndexOf(RegExp(r'[ *]')) + 1)
            .trim();
        final dart = _cToDart[type.replaceAll(' ', '')];
        if (dart == null) {
          fail('no mapping for C type "$type" in ${m.group(2)}');
        }
        types.add(dart);
      }
    }
    out[m.group(2)!] = types;
  }
  return out;
}

Map<String, List<String>> _bindings() {
  final src = File('lib/src/ffi/any_shim_bindings.dart').readAsStringSync();
  final out = <String, List<String>>{};
  for (final m in RegExp(
    r'@Native<\s*(\w+) Function\(([^)]*?)\)\s*>\([^)]*\)\s*external \w+ (any_shim_\w+)\(',
    dotAll: true,
  ).allMatches(src)) {
    final params = m
        .group(2)!
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    out[m.group(3)!] = [m.group(1)!, ...params];
  }
  return out;
}

void main() {
  test('every header function is bound with the same signature', () {
    final h = _header();
    final d = _bindings();
    expect(h, hasLength(52));
    expect(d.keys.toSet(), h.keys.toSet());
    for (final name in h.keys) {
      expect(d[name], h[name], reason: name);
    }
  });

  test('the ABI constant matches the header', () {
    final header = File(
      'native/any_shim/include/any_shim.h',
    ).readAsStringSync();
    final bindings = File(
      'lib/src/ffi/any_shim_bindings.dart',
    ).readAsStringSync();
    final h = RegExp(
      r'#define ANY_SHIM_ABI_VERSION (\d+)',
    ).firstMatch(header)!.group(1);
    final d = RegExp(
      r'const int anyShimAbiVersion = (\d+);',
    ).firstMatch(bindings)!.group(1);
    expect(d, h);
  });

  test('a library of ABI 2 (0.1), ABI 3 (native-any-v0.3.0) or ABI 4 (the '
      'first native-any-v0.8.3 assets) is refused', () {
    expect(
      () => AnyShim.verifyAbi(2),
      throwsA(
        isA<AnyShimAbiException>()
            .having((e) => e.found, 'found', 2)
            .having((e) => e.expected, 'expected', 5),
      ),
    );
    expect(() => AnyShim.verifyAbi(3), throwsA(isA<AnyShimAbiException>()));
    expect(() => AnyShim.verifyAbi(4), throwsA(isA<AnyShimAbiException>()));
    AnyShim.verifyAbi(5);
  });

  test('an ABI mismatch says how to get the pinned library', () {
    final text = '${AnyShimAbiException(4, 5)}';
    expect(
      text,
      startsWith('AnyShimAbiException: libany_shim implements ABI 4'),
    );
    expect(text, contains('another build'));
    expect(text, contains('flutter clean'));
    expect(text, contains('prebuilt'));
  });

  test('a skip for a missing library carries the prefix CI greps', () {
    expect(
      notBuiltSkipReason('macos_arm64', 'x'),
      startsWith('libany_shim is not built'),
    );
  });

  test('a skip for a library of another ABI carries the prefix CI greps', () {
    // any-native.yml fails a run whose log has it: the native suites skipped.
    expect(
      abiMismatchSkipReason(4),
      startsWith('libany_shim implements ABI 4'),
    );
  });

  test('AnyShimStatus is the header status codes, by name and value', () {
    final src = File('native/any_shim/include/any_shim.h').readAsStringSync();
    String camel(String c) {
      final w = c.toLowerCase().split('_');
      return w.first +
          w.skip(1).map((x) => x[0].toUpperCase() + x.substring(1)).join();
    }

    final header = {
      for (final m in RegExp(
        r'^#define ANY_SHIM_(?:ERR_)?(\w+) (\d+)$',
        multiLine: true,
      ).allMatches(src))
        if (m.group(1) != 'ABI_VERSION')
          camel(m.group(1)!): int.parse(m.group(2)!),
    };
    expect(header, isNotEmpty);
    expect({for (final s in AnyShimStatus.values) s.name: s.code}, header);
    for (final s in AnyShimStatus.values) {
      expect(AnyShimStatus.of(s.code), s, reason: 'of(${s.code})');
    }
  });
}
