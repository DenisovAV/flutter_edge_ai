/// `installationId` version 1 (`idv1`, frozen at 2.9.0; design 4.3).
///
/// An installation's id is a digest of what it is: its role, family, file
/// type, and each file's install path with its canonical source. The same
/// identity always gives the same id, on every platform and every start. A
/// change of the canonical form is `idv2`; a manifest keeps the id it was
/// written with.
///
/// Not in the digest: the display name, file roles, sha256 and how a name
/// was derived.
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

/// The `idv1` input, as canonical JSON: keys sorted at every level, no
/// whitespace, files sorted by path.
String idv1Json({
  required String role,
  String? family,
  String? fileType,
  required List<IdentityFile> files,
}) {
  final sorted = [...files]..sort((a, b) => a.path.compareTo(b.path));
  return canonicalJson({
    'v': 1,
    'role': role,
    'family': family,
    'fileType': fileType,
    'files': [
      for (final file in sorted) {'path': file.path, 'source': file.source},
    ],
  });
}

/// `<role>:<16 hex>`: the first 64 bits of the SHA-256 of [idv1Json].
///
/// Throws [ArgumentError] for a [role] that is not an id's role token, and
/// for two files at one path.
String installationIdV1({
  required String role,
  String? family,
  String? fileType,
  required List<IdentityFile> files,
}) {
  if (!_roleShape.hasMatch(role)) {
    throw ArgumentError.value(
      role,
      'role',
      'not a role token ([a-z][a-zA-Z]*)',
    );
  }
  final paths = <String>{};
  for (final file in files) {
    if (!paths.add(file.path)) {
      throw ArgumentError.value(file.path, 'files', 'two files at one path');
    }
  }
  final json = idv1Json(
    role: role,
    family: family,
    fileType: fileType,
    files: files,
  );
  final digest = sha256.convert(utf8.encode(json)).toString();
  return '$role:${digest.substring(0, 16)}';
}

/// Whether [id] has the shape of an installation id: a role token, `:`,
/// sixteen lowercase hex digits.
bool isInstallationId(String id) => _idShape.hasMatch(id);

final RegExp _idShape = RegExp(r'^[a-z][a-zA-Z]*:[0-9a-f]{16}$');

final RegExp _roleShape = RegExp(r'^[a-z][a-zA-Z]*$');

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
/// platform review): within the app's own container, or anywhere else.
///
/// [containerRoot] is that container, as the caller reads it this run: the
/// iOS data container (which iOS moves when it reinstalls or restores the
/// app), a sandboxed macOS container, or the home directory of a
/// non-sandboxed macOS app. Only a path under that exact root is
/// `container:<relative>`, so it keeps its id when the container moves.
/// Everything else (another app's container, a backup copy, App Group
/// paths) is `abs:<path>`, with Android's two spellings of one directory
/// made one. iOS's two spellings of the data volume, `/private/var/…` and
/// `/var/…`, are one, in the path and in the root, and in an `abs:` path. A root that is the file
/// system's own (`/`, or empty) is refused with [ArgumentError].
///
/// Paths are used byte for byte: NFC and NFD spellings of one name give two
/// ids, and so do a Windows path's case and separator spellings.
String canonicalFilePath(String path, {String? containerRoot}) {
  if (containerRoot != null) {
    var root = _iosVar(containerRoot);
    if (root.endsWith('/')) root = root.substring(0, root.length - 1);
    if (root.isEmpty) {
      throw ArgumentError.value(
        containerRoot,
        'containerRoot',
        'not a container: the file system root',
      );
    }
    final p = _iosVar(path);
    if (p.startsWith('$root/')) {
      return 'container:${p.substring(root.length + 1)}';
    }
  }
  return 'abs:${_androidAlias(_iosVar(path))}';
}

/// iOS spells the data volume both `/private/var/…` and `/var/…` (a link):
/// one spelling, so a container compares equal whichever the caller holds.
String _iosVar(String path) =>
    path == '/private/var' || path.startsWith('/private/var/')
    ? path.substring('/private'.length)
    : path;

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

/// The canonical form of [source] in `idv1` (design 4.3):
/// - network: `network:<scheme>://<host>:<port><path>` (scheme and host in
///   lower case, the port always written; no query, fragment or user info,
///   and never the auth token);
/// - asset: `asset:<AssetSource.normalizedPath>`;
/// - bundled: `bundled:<resource name>`;
/// - file: `file:` + [canonicalFilePath].
String canonicalSource(ModelSource source, {String? containerRoot}) =>
    switch (source) {
      NetworkSource(:final url) => 'network:${_canonicalUrl(url)}',
      AssetSource(:final normalizedPath) => 'asset:$normalizedPath',
      BundledSource(:final resourceName) => 'bundled:$resourceName',
      FileSource(:final path) =>
        'file:${canonicalFilePath(path, containerRoot: containerRoot)}',
    };

String _canonicalUrl(String url) {
  // Uri.parse already writes the scheme and host in lower case. An IPv6
  // host keeps its brackets, so its colons are not read as the port's.
  final uri = Uri.parse(url);
  final path = uri.path.isEmpty ? '/' : uri.path;
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return '${uri.scheme}://$host:${uri.port}$path';
}
