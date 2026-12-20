// An NPU evidence line names the vendor the engine chose: required for a
// generic build (the registry refuses one without it), and every line names
// its process, so the registry can refuse one process on two NPU vendors.

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal.dart' show NpuStack;

import '../integration_test/registry_evidence.dart';

void main() {
  final gemma = LiteRtLmModels.gemma4E2bIt;

  Map<String, Object?>? line(
    CatalogVariant v,
    PreferredBackend backend, {
    String? vendor,
  }) => evidenceLine(
    v,
    host: 'linux_x64',
    backend: backend,
    check: 'text',
    simulator: false,
    npuVendor: vendor,
    process: 42,
  );

  test('every vendor has its registry name', () {
    expect(
      {for (final v in NpuStack.values) registryNpuVendor(v)},
      {
        'qualcomm',
        'google-tensor',
        'mediatek',
        'intel',
        'apple-core-ai',
        'nvidia',
      },
    );
    expect(registryNpuVendor(null), isNull);
    expect(npuVendorOf(null), isNull);
  });

  test("a generic build's NPU line names the vendor, or is not written", () {
    expect(line(gemma.generic, PreferredBackend.npu, vendor: 'nvidia'), {
      'variant': gemma.generic.id,
      'host': 'linux_x64',
      'backend': 'npu',
      'check': 'text',
      'npu_vendor': 'nvidia',
      'process': 42,
    });
    expect(line(gemma.generic, PreferredBackend.npu), isNull);
  });

  test('an NPU build needs no vendor; no other backend carries one', () {
    expect(
      line(gemma.npuPtl, PreferredBackend.npu),
      isNot(contains('npu_vendor')),
    );
    expect(
      line(gemma.npuPtl, PreferredBackend.npu),
      containsPair('process', 42),
    );
    expect(
      line(gemma.generic, PreferredBackend.gpu, vendor: 'nvidia'),
      isNot(contains('npu_vendor')),
    );
  });
}
