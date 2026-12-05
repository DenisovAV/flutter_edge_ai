import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() {
    LiteRtWebRuntime.wasmPath =
        'https://cdn.jsdelivr.net/npm/@litertjs/core@'
        '${LiteRtWebRuntime.pinnedVersion}/wasm/';
  });

  // The pin is not cosmetic: web/litert.js is the JS half of the runtime and
  // calls the WASM entry points of the release it was built against (0.2.x
  // called loadAndCompileWebGpu; 2.x has loadModel + compileModel). Mixing
  // halves fails at the first embedding, in a browser, with an error that
  // names neither version.
  //
  // The oracle is the lockfile npm wrote, not a literal typed here: a version
  // asserted against a copy of itself cannot catch "rebuilt the bundle, forgot
  // the constant", which is the only way this drifts.
  test('the pin matches the @litertjs/core the bundle was built from', () {
    final lock = File('tool/web_build/package-lock.json');
    if (!lock.existsSync()) {
      // The lockfile ships with the package, so this only fires when the test
      // runs from somewhere without the repo layout.
      markTestSkipped('no lockfile — running outside the repo');
      return;
    }
    final packages =
        (jsonDecode(lock.readAsStringSync()) as Map)['packages'] as Map;
    final resolved =
        (packages['node_modules/@litertjs/core'] as Map)['version'] as String;

    expect(
      LiteRtWebRuntime.pinnedVersion,
      resolved,
      reason:
          'web/litert.js was built from @litertjs/core $resolved, so the WASM '
          'runtime must come from that release too. Update pinnedVersion.',
    );
  });

  // @litertjs/core 2.6.0 compiles WebGPU in fp16 when the device has
  // shader-f16, and EmbeddingGemma 300M and Gecko then embed to all-NaN or
  // all-zero vectors without an error (google-ai-edge/LiteRT#12554). The
  // source asks for fp32 (tool/web_build, `npm test` holds the source); this
  // holds the file that ships, so a bundle rebuilt from an older source or
  // copied from an older release fails here, not in a user's browser.
  test('the shipped bundle compiles WebGPU at fp32', () {
    // The file ships in the package (it is not in .pubignore), so a missing
    // one is a broken package, not a reason to skip.
    final bundle = File('web/litert_embeddings.js');
    expect(
      bundle.existsSync(),
      isTrue,
      reason: 'web/litert_embeddings.js is missing; run from the package root',
    );
    final source = bundle.readAsStringSync();
    // One WebGPU compile in the bundle, and it is the fp32 one: a second
    // `accelerator: "webgpu"` would be a compile this check does not cover.
    expect(
      RegExp(r'''accelerator:\s*["']webgpu["']''').allMatches(source),
      hasLength(1),
      reason: 'web/litert_embeddings.js must have exactly one WebGPU compile.',
    );
    final fp32WebGpu = RegExp(
      r'''accelerator:\s*["']webgpu["'],\s*'''
      r'''gpuOptions:\s*\{\s*precision:\s*["']fp32["']\s*\}''',
    );
    expect(
      fp32WebGpu.allMatches(source),
      hasLength(1),
      reason:
          'web/litert_embeddings.js must compile WebGPU with '
          "gpuOptions: {precision: 'fp32'}; rebuild it from tool/web_build.",
    );
  });

  test('the default points at the pinned release', () {
    expect(
      LiteRtWebRuntime.wasmPath,
      'https://cdn.jsdelivr.net/npm/@litertjs/core@'
      '${LiteRtWebRuntime.pinnedVersion}/wasm/',
    );
  });

  test('an app can point it at its own copy', () {
    LiteRtWebRuntime.wasmPath = '/wasm/';
    expect(LiteRtWebRuntime.wasmPath, '/wasm/');
  });
}
