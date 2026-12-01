/// `installationId` version 1 (`idv1`, frozen at 2.9.0; design 4.3).
///
/// An installation's id is a digest of what it is: its role, family, file
/// type, and each file's install path with its canonical source. The same
/// identity always gives the same id, on every platform and every start. A
/// change of the canonical form is `idv2`; a manifest keeps the id it was
/// written with.
///
/// Not in the digest: the display name, the catalog pin, file roles, sha256
/// and how a name was derived. A custom installation adds its `name`.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';

/// One file of an identity: its install path and canonical source
/// ([canonicalSource]).
final class IdentityFile {
  const IdentityFile(this.path, this.source);

  /// The path relative to the installation's root, `/`-separated.
  final String path;

  /// The canonical source string ([canonicalSource]).
  final String source;
}

/// A fileless model: what kind it is and the name that carries it.
final class FilelessIdentity {
  const FilelessIdentity({required this.kind, required this.carrier});

  final String kind;
  final String carrier;
}

/// The `idv1` input, as canonical JSON: keys sorted at every level, no
/// whitespace, files sorted by path.
String idv1Json({
  required String role,
  String? family,
  String? fileType,
  FilelessIdentity? fileless,
  required List<IdentityFile> files,
  String? name,
}) {
  final sorted = [...files]..sort((a, b) => a.path.compareTo(b.path));
  return canonicalJson({
    'v': 1,
    'role': role,
    'family': family,
    'fileType': fileType,
    'fileless': fileless == null
        ? null
        : {'kind': fileless.kind, 'carrier': fileless.carrier},
    'files': [
      for (final file in sorted) {'path': file.path, 'source': file.source},
    ],
    'name': ?name,
  });
}

/// `<role>:<16 hex>`: the first 64 bits of the SHA-256 of [idv1Json].
String installationIdV1({
  required String role,
  String? family,
  String? fileType,
  FilelessIdentity? fileless,
  required List<IdentityFile> files,
  String? name,
}) {
  final json = idv1Json(
    role: role,
    family: family,
    fileType: fileType,
    fileless: fileless,
    files: files,
    name: name,
  );
  final digest = sha256.convert(utf8.encode(json)).toString();
  return '$role:${digest.substring(0, 16)}';
}

/// Whether [id] has the shape of an installation id: a role token, `:`,
/// sixteen lowercase hex digits.
bool isInstallationId(String id) => _idShape.hasMatch(id);

final RegExp _idShape = RegExp(r'^[a-z][a-zA-Z]*:[0-9a-f]{16}$');

/// JSON with every object's keys sorted and no whitespace.
String canonicalJson(Object? value) => jsonEncode(_sorted(value));

Object? _sorted(Object? value) => switch (value) {
  Map() => {
    for (final key in (value.keys.map((k) => k as String).toList()..sort()))
      key: _sorted(value[key]),
  },
  List() => [for (final item in value) _sorted(item)],
  _ => value,
};

/// Where a `fromFile` source lies, for its canonical form (design 4.3,
/// platform review): within the app's container, or anywhere else.
///
/// The container is the iOS data container
/// (`…/Containers/Data/Application/<UUID>`), a sandboxed macOS container
/// (`/Users/<user>/Library/Containers/<bundle id>/Data`), or, on
/// non-sandboxed macOS, [macHome]. A source inside one is
/// `container:<relative>`, so it keeps its id when iOS gives the app a new
/// container. Everything else, App Group paths included, is `abs:<path>`,
/// with Android's two spellings of one directory made one.
/// The relative part is used byte for byte: NFC and NFD spellings of one
/// name give two ids.
String canonicalFilePath(String path, {String? macHome}) {
  for (final container in [_iosContainer, _macSandbox]) {
    final match = container.matchAsPrefix(path);
    if (match != null) return 'container:${_relativeTail(path, match.end)}';
  }
  if (macHome != null && macHome.isNotEmpty) {
    final home = macHome.endsWith('/')
        ? macHome.substring(0, macHome.length - 1)
        : macHome;
    if (path.startsWith('$home/')) {
      return 'container:${path.substring(home.length + 1)}';
    }
  }
  return 'abs:${_androidAlias(path)}';
}

/// One spelling for each Android path that has two: an app's data
/// directory (`/data/data/<pkg>` is `/data/user/0/<pkg>` for the primary
/// user) and the primary shared storage (`/sdcard` is
/// `/storage/emulated/0`).
String _androidAlias(String path) {
  for (final (alias, canonical) in const [
    ('/data/data/', '/data/user/0/'),
    ('/sdcard/', '/storage/emulated/0/'),
  ]) {
    if (path.startsWith(alias)) {
      return canonical + path.substring(alias.length);
    }
  }
  return path == '/sdcard' ? '/storage/emulated/0' : path;
}

String _relativeTail(String path, int end) =>
    end < path.length ? path.substring(end + 1) : '';

final RegExp _iosContainer = RegExp(
  r'^.*/Containers/Data/Application/'
  r'[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
  r'(?=/|$)',
);

final RegExp _macSandbox = RegExp(
  r'^/Users/[^/]+/Library/Containers/[^/]+/Data(?=/|$)',
);

/// The canonical form of [source] in `idv1` (design 4.3):
/// - network: `network:<scheme>://<host>:<port><path>` (scheme and host in
///   lower case, the port always written; no query, fragment or user info,
///   and never the auth token);
/// - asset: `asset:<AssetSource.normalizedPath>`;
/// - bundled: `bundled:<resource name>`;
/// - file: `file:` + [canonicalFilePath].
String canonicalSource(ModelSource source, {String? macHome}) =>
    switch (source) {
      NetworkSource(:final url) => 'network:${_canonicalUrl(url)}',
      AssetSource(:final normalizedPath) => 'asset:$normalizedPath',
      BundledSource(:final resourceName) => 'bundled:$resourceName',
      FileSource(:final path) =>
        'file:${canonicalFilePath(path, macHome: macHome)}',
    };

String _canonicalUrl(String url) {
  // Uri.parse already writes the scheme and host in lower case.
  final uri = Uri.parse(url);
  final path = uri.path.isEmpty ? '/' : uri.path;
  return '${uri.scheme}://${uri.host}:${uri.port}$path';
}
