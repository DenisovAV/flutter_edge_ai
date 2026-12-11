import 'dart:typed_data';

import 'package:meta/meta.dart';

/// How a load turns a file's location into a URL: [resolve] for
/// [InstallationFiles.url], and [release], which frees what it made once
/// the model built from the files has closed.
typedef FileUrls = ({
  Future<Uri> Function(String path) resolve,
  void Function() release,
});

/// The files of one installation as the provider of a slot role reads them:
/// read-only, by the names its spec gives them. Core owns the
/// files: a provider never deletes or moves them, and reads them only while
/// the model it built from them is open.
final class InstallationFiles {
  /// Built by core's storage for a provider's `createModel`.
  @internal
  InstallationFiles({
    required this.installationId,
    required Map<String, String> paths,
    required Future<Uint8List> Function(String path) read,
    Future<Uri> Function(String path)? url,
  }) : _paths = Map.unmodifiable(paths),
       _read = read,
       _url = url;

  /// The installation the files are.
  final String installationId;

  final Map<String, String> _paths;
  final Future<Uint8List> Function(String path) _read;
  final Future<Uri> Function(String path)? _url;

  /// The names of the files, as the spec gives them.
  List<String> get files => List.unmodifiable(_paths.keys);

  /// Where [file] is now, on this device, as of the load that built these
  /// files: do not store it across launches (on iOS an app update moves the
  /// app's data container). On the web it is a URL, or `opfs://<name>` in
  /// streaming storage: use [url] to load it.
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
  /// web a URL `fetch` loads: the download's, a bundled file's against the
  /// page, or, for a file in streaming storage, a `blob:` URL of it (the
  /// file itself, not a copy), made once per load and kept for the page.
  Future<Uri> url(String file) async {
    final at = path(file);
    if (_url case final resolve?) return resolve(at);
    final uri = Uri.tryParse(at);
    return uri != null && uri.hasScheme && uri.scheme.length > 1
        ? uri
        : Uri.file(at);
  }

  /// [file]'s bytes, the whole file in memory: for a small file, or on the
  /// web; natively a large one is opened by [path].
  Future<Uint8List> readBytes(String file) async => _read(path(file));
}
