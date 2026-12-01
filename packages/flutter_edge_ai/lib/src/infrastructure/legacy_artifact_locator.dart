import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart'
    show installationDirectoryName, isAbsoluteAppPath;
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
        FileSource(path: final file) when isAbsoluteAppPath(file) =>
          'app:$file',
        BundledSource(:final resourceName) when !bundledResourcesAreCopies() =>
          'bundle:$resourceName',
        _ => 'legacy:$path',
      };
    }
    if (mode == WebStorageMode.none) {
      return 'none:${installationDirectoryName(installationId)}/$path';
    }
    return switch (source) {
      // FileSource refuses construction on the web, so no web record has
      // one; were it read, a relative path is the page's URL.
      FileSource(path: final url) => 'app:${Uri.base.resolve(url)}',
      NetworkSource(:final url) =>
        mode == WebStorageMode.streaming ? 'opfs:$path' : cacheKey(url),
      AssetSource(:final normalizedPath) => cacheKey(normalizedPath),
      BundledSource(:final resourceName) => cacheKey(resourceName),
    };
  }

  /// The key of a Cache API entry 2.8 wrote: its normalized URL,
  /// percent-encoded (B124).
  static String cacheKey(String url) =>
      'cache:$legacyCacheName|${Uri.encodeComponent(UrlUtils.normalizeUrl(url))}';
}
