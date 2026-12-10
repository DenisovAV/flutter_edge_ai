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
  const IdentityFile(this.path, this.source, {this.role});

  /// The path relative to the installation's root, `/`-separated.
  final String path;

  /// The canonical source string ([canonicalSource]).
  final String source;

  /// What the file is to its model, for a role whose spec names it
  /// (imageGen): the same files read in other roles are another
  /// installation. Absent from the digest when null, so the other roles'
  /// ids are unchanged.
  final String? role;
}

/// What a fileless installation is (design 11): a model the operating
/// system provides, which core stores no file of. Its [carrier] is the name
/// its spec carries in place of a file, which never names one.
final class FilelessIdentity {
  const FilelessIdentity({required this.kind, required this.carrier});

  /// What provides it: `builtIn` (a built-in OS model).
  final String kind;

  /// The name the model is installed and uninstalled under.
  final String carrier;

  Map<String, Object?> toJson() => {'kind': kind, 'carrier': carrier};
}

/// The `idv1` input, as canonical JSON: keys sorted at every level, no
/// whitespace, files sorted by path. [fileless] is a key only when given
/// (PR 5), so the ids of file installations are those of PR 1.
String idv1Json({
  required String role,
  String? family,
  String? fileType,
  required List<IdentityFile> files,
  FilelessIdentity? fileless,
}) {
  final sorted = [...files]..sort((a, b) => a.path.compareTo(b.path));
  return canonicalJson({
    'v': 1,
    'role': role,
    'family': family,
    'fileType': fileType,
    'files': [
      for (final file in sorted)
        {'path': file.path, 'source': file.source, 'role': ?file.role},
    ],
    'fileless': ?fileless?.toJson(),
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
  FilelessIdentity? fileless,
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
  if (fileless != null && files.isNotEmpty) {
    throw ArgumentError.value(
      files,
      'files',
      'a fileless installation has none',
    );
  }
  final json = idv1Json(
    role: role,
    family: family,
    fileType: fileType,
    files: files,
    fileless: fileless,
  );
  final digest = sha256.convert(utf8.encode(json)).toString();
  return '$role:${digest.substring(0, 16)}';
}

/// The id of a model with no manifest: one
/// file of [role] that the 2.8 path installed (`fromFile`, bundled, or an
/// earlier release), or any web install, listed by its record [name] and
/// [source]. `idv1` over that one file, with no family and no file type;
/// a `fromFile` source is `file:<path as recorded>`, byte for byte. The
/// record keeps the path it was installed from, which is read in a moved
/// iOS data container (an update, a restore): the id stays.
String legacyInstallationId({
  required String role,
  required String name,
  required ModelSource source,
}) => installationIdV1(
  role: role,
  files: [
    IdentityFile(name, switch (source) {
      FileSource(:final path) => 'file:$path',
      _ => canonicalSource(source),
    }),
  ],
);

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

/// The canonical form of [source] in `idv1` (design 4.3):
/// - network: `network:<scheme>://<host>:<port><path>` (scheme and host in
///   lower case, the port always written; no query, fragment or user info,
///   and never the auth token);
/// - asset: `asset:<AssetSource.normalizedPath>`;
/// - bundled: `bundled:<resource name>`.
///
/// A `fromFile` source ([FileSource]) is refused with [ArgumentError]: under
/// seam rule B a `fromFile` install stays on the 2.8 path, so no
/// installation is made of one.
String canonicalSource(ModelSource source) => switch (source) {
  NetworkSource(:final url) => 'network:${_canonicalUrl(url)}',
  AssetSource(:final normalizedPath) => 'asset:$normalizedPath',
  BundledSource(:final resourceName) => 'bundled:$resourceName',
  FileSource() => throw ArgumentError.value(
    source,
    'source',
    'fromFile installations are not supported by install storage v2 yet',
  ),
};

String _canonicalUrl(String url) {
  // Uri.parse already writes the scheme and host in lower case. An IPv6
  // host keeps its brackets, so its colons are not read as the port's.
  final uri = Uri.parse(url);
  final path = uri.path.isEmpty ? '/' : uri.path;
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return '${uri.scheme}://$host:${uri.port}$path';
}
