import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';

/// [ArtifactBytes] on the web. A probe reports a Cache API entry or an OPFS
/// file it finds as present and anything else as unknown, never absent: the
/// lookups answer false on an error too, and an absence concluded from an
/// error would detach a live reference. Strict web probes come with PR 4
/// (B124).
final class WebArtifactBytes implements ArtifactBytes {
  WebArtifactBytes({this.isCached, this.isOpfsFile});

  /// Whether the Cache API holds the key, when the cache service is there.
  final Future<bool> Function(String key)? isCached;

  /// Whether OPFS holds the file, in `streaming` mode.
  final Future<bool> Function(String path)? isOpfsFile;

  @override
  Future<void> settle(String key) async {}

  @override
  Future<ArtifactProbe> probe(String key) async {
    final colon = key.indexOf(':');
    final kind = key.substring(0, colon);
    final rest = key.substring(colon + 1);
    final found = switch (kind) {
      'app' => true,
      'cache' => await isCached?.call(
        Uri.decodeComponent(rest.substring(rest.indexOf('|') + 1)),
      ),
      'opfs' => await isOpfsFile?.call(rest),
      _ => null,
    };
    return found == true
        ? const ArtifactProbe(ArtifactPresence.present)
        : ArtifactProbe.unknown;
  }
}
