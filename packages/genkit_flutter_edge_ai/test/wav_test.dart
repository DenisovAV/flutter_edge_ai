import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/src/converters/request_converter.dart'
    show LoadedMedia;
import 'package:genkit_flutter_edge_ai/src/converters/wav.dart';
import 'package:genkit_flutter_edge_ai/src/media_actions.dart';

/// A RIFF/WAVE file built chunk by chunk.
Uint8List _wav({
  int format = 1,
  int channels = 1,
  int rate = 16000,
  int bits = 16,
  List<int> data = const [1, 0, 2, 0],
  bool listFirst = false,
  int extensibleSubformat = 1,
}) {
  final b = BytesBuilder();
  void u32(int v) => b.add([v & 0xff, v >> 8 & 0xff, v >> 16 & 0xff, v >> 24]);
  void chunk(String id, List<int> body) {
    b.add(id.codeUnits);
    u32(body.length);
    b.add(body);
    if (body.length.isOdd) b.addByte(0);
  }

  final fmt = BytesBuilder();
  void fu16(int v) => fmt.add([v & 0xff, v >> 8]);
  void fu32(int v) =>
      fmt.add([v & 0xff, v >> 8 & 0xff, v >> 16 & 0xff, v >> 24]);
  fu16(format);
  fu16(channels);
  fu32(rate);
  fu32(rate * channels * bits ~/ 8);
  fu16(channels * bits ~/ 8);
  fu16(bits);
  if (format == 0xFFFE) {
    fu16(22); // cbSize
    fu16(bits); // valid bits
    fu32(4); // channel mask
    fu16(extensibleSubformat); // first two bytes of the subformat GUID
    fmt.add(List.filled(14, 0));
  }
  final body = BytesBuilder()..add('WAVE'.codeUnits);
  final inner = BytesBuilder();
  void innerChunk(String id, List<int> data) {
    inner.add(id.codeUnits);
    inner.add([
      data.length & 0xff,
      data.length >> 8 & 0xff,
      data.length >> 16 & 0xff,
      data.length >> 24,
    ]);
    inner.add(data);
    if (data.length.isOdd) inner.addByte(0);
  }

  if (listFirst) innerChunk('LIST', 'INFOISFT'.codeUnits);
  innerChunk('fmt ', fmt.toBytes());
  innerChunk('data', data);
  body.add(inner.toBytes());
  chunk('RIFF', body.toBytes());
  return b.toBytes();
}

LoadedMedia _media(Uint8List bytes, [String? type]) =>
    (bytes: bytes, kind: 'audio', declaredType: type);

Matcher get _invalid => throwsA(
  isA<GenkitException>().having(
    (e) => e.status,
    'status',
    StatusCode.invalidArgument,
  ),
);

void main() {
  test('a LIST chunk before fmt is skipped', () {
    expect(pcm16kMonoOf(_media(_wav(listFirst: true))), [1, 0, 2, 0]);
  });

  test('WAVE_FORMAT_EXTENSIBLE 16-bit PCM mono is taken', () {
    expect(pcm16kMonoOf(_media(_wav(format: 0xFFFE))), [1, 0, 2, 0]);
  });

  test('WAVE_FORMAT_EXTENSIBLE with a non-PCM subformat is refused', () {
    expect(
      () => pcm16kMonoOf(_media(_wav(format: 0xFFFE, extensibleSubformat: 3))),
      _invalid,
    );
  });

  test('stereo, 8-bit and an odd-length data chunk are refused', () {
    expect(() => pcm16kMonoOf(_media(_wav(channels: 2))), _invalid);
    expect(() => pcm16kMonoOf(_media(_wav(bits: 8))), _invalid);
    expect(() => pcm16kMonoOf(_media(_wav(data: [1, 0, 2]))), _invalid);
  });

  test('audio/L16 with two channels is refused', () {
    expect(
      () =>
          pcm16kMonoOf(_media(Uint8List(4), 'audio/l16;rate=16000;channels=2')),
      _invalid,
    );
  });

  test('audio/L16 is little-endian; endianness=big is swapped', () {
    final bytes = Uint8List.fromList([0x12, 0x34, 0x56, 0x78]);
    expect(pcm16kMonoOf(_media(bytes, 'audio/l16;rate=16000')), bytes);
    expect(pcm16kMonoOf(_media(bytes, 'audio/l16;rate=16000;endianness=big')), [
      0x34,
      0x12,
      0x78,
      0x56,
    ]);
  });

  test('readWav reads what pcm16ToWav writes', () {
    final wav = readWav(pcm16ToWav(Uint8List.fromList([1, 2, 3, 4]), 8000))!;
    expect(wav.sampleRate, 8000);
    expect(wav.pcm, [1, 2, 3, 4]);
  });

  // n3: the endianness parameter is read case-insensitively, and a value
  // other than little or big is refused, not read as little-endian.
  test('endianness is little or big, any case; anything else is refused', () {
    final bytes = Uint8List.fromList([0x12, 0x34]);
    expect(pcm16kMonoOf(_media(bytes, 'audio/l16;rate=16000;endianness=BIG')), [
      0x34,
      0x12,
    ]);
    expect(
      pcm16kMonoOf(_media(bytes, 'audio/l16;rate=16000;endianness=Little')),
      [0x12, 0x34],
    );
    expect(
      () =>
          pcm16kMonoOf(_media(bytes, 'audio/l16;rate=16000;endianness=middle')),
      _invalid,
    );
  });
}
