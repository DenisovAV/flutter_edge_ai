// A PNG writer for GeneratedImage.toPng: no dependency, one filter (none),
// the zlib stream from dart:io natively and stored blocks on the web.

import 'dart:typed_data';

import 'zlib_compress.dart';

/// [pixels] (`width * height` RGB or RGBA pixels, row by row) as a PNG.
Uint8List encodePng({
  required int width,
  required int height,
  required bool alpha,
  required Uint8List pixels,
}) {
  final channels = alpha ? 4 : 3;
  final stride = width * channels;
  // Each row starts with its filter byte (0: none).
  final raw = Uint8List((stride + 1) * height);
  for (var y = 0; y < height; y++) {
    raw.setRange(
      y * (stride + 1) + 1,
      (y + 1) * (stride + 1),
      pixels,
      y * stride,
    );
  }
  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, alpha ? 6 : 2) // colour type: RGBA or RGB
    ..setUint8(10, 0) // compression
    ..setUint8(11, 0) // filter
    ..setUint8(12, 0); // interlace
  final out = BytesBuilder(copy: false)
    ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  _chunk(out, 'IHDR', header.buffer.asUint8List());
  _chunk(out, 'IDAT', zlibCompress(raw));
  _chunk(out, 'IEND', Uint8List(0));
  return out.toBytes();
}

void _chunk(BytesBuilder out, String type, Uint8List data) {
  final typeBytes = Uint8List.fromList(type.codeUnits);
  out
    ..add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List())
    ..add(typeBytes)
    ..add(data);
  // Over the type and the data in place: no copy of a large IDAT.
  var crc = 0xFFFFFFFF;
  for (var i = 0; i < typeBytes.length; i++) {
    crc = _crcTable[(crc ^ typeBytes[i]) & 0xFF] ^ (crc >>> 8);
  }
  for (var i = 0; i < data.length; i++) {
    crc = _crcTable[(crc ^ data[i]) & 0xFF] ^ (crc >>> 8);
  }
  out.add(
    (ByteData(
      4,
    )..setUint32(0, (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF)).buffer.asUint8List(),
  );
}

final List<int> _crcTable = List.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
  }
  return c;
});
