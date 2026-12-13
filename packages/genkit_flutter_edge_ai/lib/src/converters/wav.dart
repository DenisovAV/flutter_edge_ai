import 'dart:typed_data';

/// [pcm] (16-bit little-endian mono samples at [sampleRate]) as a WAV file.
Uint8List pcm16ToWav(Uint8List pcm, int sampleRate) {
  const headerSize = 44;
  final out = Uint8List(headerSize + pcm.length);
  final data = ByteData.sublistView(out);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      out[offset + i] = value.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little); // fmt chunk size
  data.setUint16(20, 1, Endian.little); // PCM
  data.setUint16(22, 1, Endian.little); // mono
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, sampleRate * 2, Endian.little); // byte rate
  data.setUint16(32, 2, Endian.little); // block align
  data.setUint16(34, 16, Endian.little); // bits per sample
  ascii(36, 'data');
  data.setUint32(40, pcm.length, Endian.little);
  out.setRange(headerSize, out.length, pcm);
  return out;
}

/// The PCM of a WAV file and its format.
typedef WavPcm = ({
  Uint8List pcm,
  int sampleRate,
  int channels,
  int bitsPerSample,
  int format,
});

/// Reads [bytes] as a RIFF/WAVE file, or returns null when it is not one.
/// [WavPcm.format] is the `fmt ` chunk's format code (1 = PCM); for
/// `WAVE_FORMAT_EXTENSIBLE` (0xFFFE) it is the subformat's code instead,
/// so an extensible PCM file reads as PCM.
WavPcm? readWav(Uint8List bytes) {
  if (bytes.length < 12 ||
      String.fromCharCodes(bytes, 0, 4) != 'RIFF' ||
      String.fromCharCodes(bytes, 8, 12) != 'WAVE') {
    return null;
  }
  final data = ByteData.sublistView(bytes);
  int? format, channels, sampleRate, bits;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes, offset, offset + 4);
    final size = data.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'fmt ' && body + 16 <= bytes.length) {
      format = data.getUint16(body, Endian.little);
      if (format == 0xFFFE && size >= 26 && body + 26 <= bytes.length) {
        // The subformat GUID starts at offset 24; its first two bytes are
        // the format code.
        format = data.getUint16(body + 24, Endian.little);
      }
      channels = data.getUint16(body + 2, Endian.little);
      sampleRate = data.getUint32(body + 4, Endian.little);
      bits = data.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      if (format == null) return null;
      final end = body + size > bytes.length ? bytes.length : body + size;
      return (
        pcm: Uint8List.sublistView(bytes, body, end),
        sampleRate: sampleRate!,
        channels: channels!,
        bitsPerSample: bits!,
        format: format,
      );
    }
    // Chunks are padded to an even size.
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  return null;
}
