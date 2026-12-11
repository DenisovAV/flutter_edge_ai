import 'dart:typed_data';

/// [data] as a zlib stream of stored (uncompressed) blocks.
Uint8List zlibCompress(Uint8List data) {
  const max = 0xFFFF;
  final out = BytesBuilder(copy: false)..add(const [0x78, 0x01]);
  var offset = 0;
  do {
    final length = (data.length - offset).clamp(0, max);
    final last = offset + length >= data.length;
    out
      ..addByte(last ? 1 : 0)
      ..addByte(length & 0xFF)
      ..addByte(length >> 8)
      ..addByte(~length & 0xFF)
      ..addByte((~length >> 8) & 0xFF)
      ..add(Uint8List.sublistView(data, offset, offset + length));
    offset += length;
  } while (offset < data.length);
  var a = 1, b = 0;
  for (final byte in data) {
    a = (a + byte) % 65521;
    b = (b + a) % 65521;
  }
  final adler = (b << 16) | a;
  out.add([
    adler >> 24 & 0xFF,
    adler >> 16 & 0xFF,
    adler >> 8 & 0xFF,
    adler & 0xFF,
  ]);
  return out.toBytes();
}
