import 'dart:typed_data';

import 'package:meta/meta.dart';

/// The files of one installation as the provider of a slot role reads them
/// (design 6.5): read-only, by the names its spec gives them. Core owns the
/// files: a provider never deletes or moves them, and reads them only while
/// the model it built from them is open.
final class InstallationFiles {
  /// Built by core's storage for a provider's `createModel`.
  @internal
  InstallationFiles({
    required this.installationId,
    required Map<String, String> paths,
    required Map<String, String?> sha256,
    required Future<Uint8List> Function(String path) read,
  }) : _paths = Map.unmodifiable(paths),
       _sha256 = Map.unmodifiable(sha256),
       _read = read;

  /// The installation the files are.
  final String installationId;

  final Map<String, String> _paths;
  final Map<String, String?> _sha256;
  final Future<Uint8List> Function(String path) _read;

  /// The names of the files, as the spec gives them.
  List<String> get files => List.unmodifiable(_paths.keys);

  /// Where [file] is now, on this device. Read it each time it is needed: on
  /// iOS an app update can move the app's data container. [ArgumentError]
  /// for a name that is not one of [files].
  String path(String file) =>
      _paths[file] ??
      (throw ArgumentError.value(
        file,
        'file',
        'is not a file of installation $installationId (${files.join(', ')})',
      ));

  /// [file]'s location as a URI: natively a `file:` URI of [path]; on the
  /// web the URL the browser serves it at (a `blob:` URL or the download's).
  Future<Uri> url(String file) async {
    final at = path(file);
    final uri = Uri.tryParse(at);
    return uri != null && uri.hasScheme && uri.scheme.length > 1
        ? uri
        : Uri.file(at);
  }

  /// [file]'s bytes.
  Future<Uint8List> readBytes(String file) async => _read(path(file));

  /// The SHA-256 the install checked [file] against (lowercase hex), or null
  /// when it was installed without one.
  String? sha256Of(String file) {
    path(file);
    return _sha256[file];
  }
}
