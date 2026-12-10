import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

/// The SHA-256 of the file at [path], lowercase hex, read as a stream (a
/// model file can be gigabytes). Native only.
Future<String> sha256OfFile(String path) async =>
    (await sha256.bind(File(path).openRead()).first).toString();
