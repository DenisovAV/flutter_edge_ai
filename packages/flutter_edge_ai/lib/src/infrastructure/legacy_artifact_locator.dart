import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';

/// Where 2.8 put a file of the four old roles, which stays there (adopted in
/// place, design 10.1):
/// - natively, a `fromFile` source is the app's own file, `app:<path>`; an
///   iOS (or desktop) bundled resource is read in place, `bundle:<name>`;
///   everything else is core's file in the legacy storage root,
///   `legacy:<path>`;
/// - on the web, `none` mode keeps nothing, `none:<id>/<path>`; a
///   `fromFile` URL is `app:<url>`; a network file is a Cache API entry keyed
///   by its normalized URL, or in `streaming` mode an OPFS root file; an
///   asset or bundled resource is a Cache API entry keyed by its normalized
///   path or name.
final class LegacyArtifactLocator implements ArtifactLocator {
  const LegacyArtifactLocator.native({required this.bundledResourcesAreCopies})
    : webStorageMode = null;

  const LegacyArtifactLocator.web(WebStorageMode this.webStorageMode)
    : bundledResourcesAreCopies = _never;

  static bool _never() => false;

  /// Whether a bundled resource is copied into the storage root (Android),
  /// read at each call.
  final bool Function() bundledResourcesAreCopies;

  /// Null natively.
  final WebStorageMode? webStorageMode;

  /// The Cache API cache 2.8 keeps model bytes in.
  static const String legacyCacheName = 'flutter_gemma_models';

  @override
  String locate({
    required String installationId,
    required String path,
    required ModelSource source,
  }) {
    final mode = webStorageMode;
    if (mode == null) {
      return switch (source) {
        FileSource(path: final file) when _isAbsolute(file) => 'app:$file',
        BundledSource(:final resourceName) when !bundledResourcesAreCopies() =>
          'bundle:$resourceName',
        _ => 'legacy:$path',
      };
    }
    if (mode == WebStorageMode.none) return 'none:$installationId/$path';
    return switch (source) {
      FileSource(path: final url) => 'app:$url',
      NetworkSource(:final url) =>
        mode == WebStorageMode.streaming
            ? 'opfs:$path'
            : 'cache:$legacyCacheName|${UrlUtils.normalizeUrl(url)}',
      AssetSource(:final normalizedPath) =>
        'cache:$legacyCacheName|${UrlUtils.normalizeUrl(normalizedPath)}',
      BundledSource(:final resourceName) =>
        'cache:$legacyCacheName|${UrlUtils.normalizeUrl(resourceName)}',
    };
  }

  static bool _isAbsolute(String path) =>
      path.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);
}
