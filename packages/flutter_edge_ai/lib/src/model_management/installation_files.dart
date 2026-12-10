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
    required Future<Uint8List> Function(String path) read,
  }) : _paths = Map.unmodifiable(paths),
       _read = read;

  /// The installation the files are.
  final String installationId;

  final Map<String, String> _paths;
  final Future<Uint8List> Function(String path) _read;

  /// The names of the files, as the spec gives them.
  List<String> get files => List.unmodifiable(_paths.keys);

  /// Where [file] is now, on this device, as of the load that built these
  /// files: do not store it across launches (on iOS an app update moves the
  /// app's data container). On the web it is the URL the file is read from.
  /// Open a large file by this path natively rather than through
  /// [readBytes]. [ArgumentError] for a name that is not one of [files].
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

  /// [file]'s bytes, the whole file in memory: for a small file, or on the
  /// web; natively a large one is opened by [path].
  Future<Uint8List> readBytes(String file) async => _read(path(file));
}
