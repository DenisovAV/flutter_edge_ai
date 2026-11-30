// The sentences core refuses `uninstallModel` with when it would delete a
// file the active embedding, speech-to-text or text-to-speech model reads,
// one per kind, held to a golden file beside the install-time refusals'
// (active_file_refusals.golden.txt, which the example parses as exactly the
// four install sentences).
//
// UPDATE_GOLDENS=1 flutter test test/catalog/active_file_removal_refusal_golden_test.dart
// rewrites it (refused when CI is set).

import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeFileRemovalRefusal;
import 'package:flutter_test/flutter_test.dart';

const goldenPath = 'test/catalog/active_file_removal_refusals.golden.txt';

void main() {
  test('the removal refusal of each kind is the golden sentence', () {
    final sentences = [
      activeFileRemovalRefusal(
        't.model',
        EmbeddingModelSpec(
          name: 'emb',
          modelSource: ModelSource.network('https://example.com/emb.tflite'),
          tokenizerSource: ModelSource.network('https://example.com/t.model'),
        ),
      ),
      activeFileRemovalRefusal(
        'stt.tflite',
        SttModelSpec(
          name: 'stt',
          modelSource: ModelSource.network('https://example.com/stt.tflite'),
          tokenizerSource: ModelSource.network('https://example.com/t.json'),
          sttModelType: SttModelType.moonshine,
        ),
      ),
      activeFileRemovalRefusal(
        'matcha__a.tflite',
        TtsModelSpec(
          name: 'matcha',
          sources: [ModelSource.network('https://example.com/m/a.tflite')],
          ttsModelType: TtsModelType.matcha,
        ),
      ),
    ];
    final text = '${sentences.join('\n')}\n';
    final golden = File(goldenPath);
    if (Platform.environment['UPDATE_GOLDENS'] == '1') {
      if (Platform.environment['CI'] != null) {
        fail('UPDATE_GOLDENS is refused on CI');
      }
      golden.writeAsStringSync(text);
    }
    expect(text, golden.readAsStringSync());
  });
}
