import 'dart:typed_data';

import 'package:flutter_edge_ai/src/interface.dart';
import 'package:flutter_edge_ai/src/streaming_speech.dart'
    show SpeechChunk, SpeechTextStream;
import 'package:flutter_test/flutter_test.dart';

final class _FakeSynth extends SpeechSynthesizer {
  @override
  bool get supportsStreaming => false;

  @override
  Stream<SpeechChunk> synthesizeStream(String text) =>
      Stream.error(UnsupportedError('this model does not stream'));

  @override
  SpeechTextStream openTextStream() =>
      throw UnsupportedError('this model does not stream');

  @override
  int get sampleRate => 22050;
  @override
  Future<Uint8List> synthesize(String text) async => Uint8List(4);
  @override
  Future<void> closeModel() async {}
}

void main() {
  test('SpeechSynthesizer exposes synthesize/sampleRate/close', () async {
    final SpeechSynthesizer s = _FakeSynth();
    expect(s.sampleRate, 22050);
    expect(await s.synthesize('hi'), isA<Uint8List>());
    await s.close();
  });
}
