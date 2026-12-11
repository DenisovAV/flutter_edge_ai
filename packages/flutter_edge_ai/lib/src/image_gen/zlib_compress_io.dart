import 'dart:io';
import 'dart:typed_data';

/// [data] as a zlib stream.
Uint8List zlibCompress(Uint8List data) =>
    Uint8List.fromList(ZLibEncoder().convert(data));
