// The `@litert-lm/core` version lives in one place,
// `liteRtLmWebRuntimeVersion`: the web arm is written and measured against
// it, and its messages quote it. The pages and the setup snippets this
// repository ships must import exactly that version, or an app copies a
// loader for a runtime the package was never run on.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:litertlm_dart/internal.dart';
import 'package:test/test.dart';

/// Files that carry the module script or its version, relative to this
/// package. The codelabs and the website run the published packages and move
/// with a release.
const _carriers = [
  'README.md',
  '../flutter_edge_ai_litertlm/README.md',
  '../flutter_edge_ai/example/web/index.html',
  '../genkit_flutter_edge_ai/example/web/index.html',
  '../flutter_edge_ai/skills/flutter-edge-ai-inference/references/platform-setup.md',
  'skills/litertlm-dart-web/SKILL.md',
];

/// Files that speak of the runtime without a module script: any version
/// they name as the current one must be the pinned one (history is written
/// without the `@litert-lm/core 0.x` form).
const _prose = [
  '../flutter_edge_ai/skills/flutter-edge-ai-rag/SKILL.md',
  'skills/litertlm-dart-setup/SKILL.md',
];

/// The agent skill that teaches the module script: an agent copies it as
/// written, so it must be this release's script character for character.
const _shimCarrier = 'skills/litertlm-dart-web/SKILL.md';

/// `@litert-lm/core` with a version, however it is written: a URL
/// (`@litert-lm/core@0.18.0/+esm`), an `npm i @litert-lm/core@0.18.0`, a
/// prose `@litert-lm/core` 0.18.0 or `@litert-lm/core 0.18.0`.
final _pin = RegExp(r'@litert-lm/core(?:@|`? )(\d+\.\d+\.\d+)');

void main() {
  test('the module URL is the pinned version on jsDelivr', () {
    expect(
      liteRtLmWebModuleUrl,
      'https://cdn.jsdelivr.net/npm/@litert-lm/core@'
      '$liteRtLmWebRuntimeVersion/+esm',
    );
  });

  for (final path in _carriers) {
    test('$path imports @litert-lm/core $liteRtLmWebRuntimeVersion', () {
      final text = File(path).readAsStringSync();
      final pins = _pin.allMatches(text).map((m) => m.group(1)).toList();
      expect(pins, isNotEmpty, reason: '$path names no version any more');
      expect(pins, everyElement(liteRtLmWebRuntimeVersion));
    });
  }

  test('$_shimCarrier carries the module script verbatim', () {
    expect(
      File(_shimCarrier).readAsStringSync(),
      contains(liteRtLmWebModuleShim),
    );
  });

  for (final path in _prose) {
    test('$path names no @litert-lm/core but $liteRtLmWebRuntimeVersion', () {
      final pins = _pin.allMatches(File(path).readAsStringSync());
      expect(
        pins.map((m) => m.group(1)),
        everyElement(liteRtLmWebRuntimeVersion),
      );
    });
  }

  // The web EG2 suites compare against the native goldens: those must come
  // from the LiteRT-LM release the page runs, or a drift between releases
  // reads as a fault (0.19.0's audio scored 0.930 against the 0.18 golden).
  for (final golden in ['eg2_audio_golden.json', 'eg2_text_golden.json']) {
    test(
      '$golden comes from LiteRT-LM $liteRtLmWebRuntimeVersion\'s major.minor',
      () {
        final json =
            jsonDecode(
                  File(
                    '../flutter_edge_ai/example/integration_test/goldens/$golden',
                  ).readAsStringSync(),
                )
                as Map<String, Object?>;
        final runtime = (json['runtime']! as Map)['litert-lm'] as String;
        String majorMinor(String v) => v.split('.').take(2).join('.');
        expect(majorMinor(runtime), majorMinor(liteRtLmWebRuntimeVersion));
      },
    );
  }
}
