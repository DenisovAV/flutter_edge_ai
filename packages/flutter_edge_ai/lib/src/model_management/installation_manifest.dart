/// Installation manifests, `schema: 1` (design 4.4).
///
/// One manifest per installation, keyed by its `installationId`
/// ([installationIdV1]). It names each file the installation uses as an
/// artifact, where the bytes are, with the fingerprint that tells whether the
/// reference still holds. The fields here are those the format needs today;
/// later PRs of 2.9.0 add theirs before the schema is frozen at the release.
library;

import 'dart:convert';

import 'package:flutter_edge_ai/src/model_management/installation_id.dart';

/// The manifest schema this release writes and reads.
const int manifestSchema = 1;

/// The roles this release knows. A manifest of another role is foreign.
const Set<String> knownManifestRoles = {'inference', 'embedding', 'stt', 'tts'};

/// The state of an installation.
///
/// Frozen with [manifestSchema]: a release that adds a state writes a new
/// schema, so this release classifies its manifests as foreign instead of
/// corrupt.
enum InstallationState {
  /// Installed by this release.
  installed,

  /// A required reference failed its fingerprint and was detached. Never
  /// activated; a reinstall of the same id repairs it.
  damaged,
}

/// One file an installation uses.
final class ManifestFile {
  const ManifestFile({
    required this.path,
    required this.role,
    required this.required,
    required this.source,
    required this.artifact,
    required this.sizeBytes,
    this.sha256,
  });

  /// The install path relative to the installation, `/`-separated. For the
  /// four old roles it is also the 2.8 record id.
  final String path;

  /// `model`, `tokenizer`, `lora`, `member` or `bundle` for the four old
  /// roles.
  final String role;

  /// A failed required reference damages the installation; a failed optional
  /// one is dropped.
  final bool required;

  /// The source, in the 2.8 record's form: `{"type": "network", "url": …}`.
  final Map<String, Object?> source;

  /// Where the bytes are ([isArtifactKey]).
  final String artifact;

  /// The size the fingerprint holds the bytes to.
  final int sizeBytes;

  /// Present only when the install hashed the file.
  final String? sha256;

  Map<String, Object?> toJson() => {
    'path': path,
    'role': role,
    'required': required,
    'source': source,
    'artifact': artifact,
    'sizeBytes': sizeBytes,
    'sha256': ?sha256,
  };

  static ManifestFile? tryParse(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final path = json['path'];
    final role = json['role'];
    final required = json['required'];
    final source = json['source'];
    final artifact = json['artifact'];
    final size = json['sizeBytes'];
    final sha = json['sha256'];
    if (path is! String ||
        !isSafeRelativePath(path) ||
        role is! String ||
        role.isEmpty ||
        required is! bool ||
        source is! Map<String, dynamic> ||
        source['type'] is! String ||
        artifact is! String ||
        !isArtifactKey(artifact) ||
        size is! int ||
        (sha != null && sha is! String)) {
      return null;
    }
    return ManifestFile(
      path: path,
      role: role,
      required: required,
      source: Map.unmodifiable(source),
      artifact: artifact,
      sizeBytes: size,
      sha256: sha as String?,
    );
  }
}

/// A catalog pin: the package catalog and the variant an installation came
/// from (S1). Written only for `fromCatalog` installs.
final class CatalogPin {
  const CatalogPin({required this.name, required this.variant});

  final String name;
  final String variant;

  Map<String, Object?> toJson() => {'name': name, 'variant': variant};
}

/// A manifest of this release.
final class InstallationManifest {
  InstallationManifest({
    required this.installationId,
    required this.role,
    required this.displayName,
    required this.state,
    required this.rev,
    required this.identity,
    required this.installedAt,
    required List<ManifestFile> files,
    this.catalog,
  }) : files = List.unmodifiable(files);

  final String installationId;
  final String role;
  final String displayName;
  final InstallationState state;

  /// Raised by every write of this manifest.
  final int rev;

  final CatalogPin? catalog;

  /// The role-typed identity that rebuilds the spec.
  final Map<String, Object?>? identity;
  final DateTime installedAt;
  final List<ManifestFile> files;

  Map<String, Object?> toJson() => {
    'schema': manifestSchema,
    'installationId': installationId,
    'role': role,
    'displayName': displayName,
    'state': state.name,
    'rev': rev,
    'catalog': ?catalog?.toJson(),
    'identity': identity,
    'installedAt': installedAt.toUtc().toIso8601String(),
    'files': [for (final file in files) file.toJson()],
  };

  String encode() => jsonEncode(toJson());

  /// The manifest in [json], stored under [installationId]; null when it is
  /// not a manifest of this release.
  static InstallationManifest? tryParse(
    Map<String, dynamic> json,
    String installationId,
  ) {
    if (json['schema'] != manifestSchema ||
        json['installationId'] != installationId ||
        !isInstallationId(installationId)) {
      return null;
    }
    final role = json['role'];
    final displayName = json['displayName'];
    final stateName = json['state'];
    final rev = json['rev'];
    final catalog = json['catalog'];
    final identity = json['identity'];
    final installedAt = json['installedAt'];
    final filesJson = json['files'];
    final state = InstallationState.values
        .where((s) => s.name == stateName)
        .firstOrNull;
    if (role is! String ||
        !knownManifestRoles.contains(role) ||
        !installationId.startsWith('$role:') ||
        displayName is! String ||
        state == null ||
        rev is! int ||
        (identity != null && identity is! Map<String, dynamic>) ||
        installedAt is! String ||
        DateTime.tryParse(installedAt) == null ||
        filesJson is! List) {
      return null;
    }
    CatalogPin? pin;
    if (catalog != null) {
      if (catalog case {
        'name': final String name,
        'variant': final String variant,
      }) {
        pin = CatalogPin(name: name, variant: variant);
      } else {
        return null;
      }
    }
    final files = <ManifestFile>[];
    final paths = <String>{};
    for (final entry in filesJson) {
      final file = ManifestFile.tryParse(entry);
      if (file == null || !paths.add(file.path)) return null;
      files.add(file);
    }
    return InstallationManifest(
      installationId: installationId,
      role: role,
      displayName: displayName,
      state: state,
      rev: rev,
      catalog: pin,
      identity: identity == null
          ? null
          : Map.unmodifiable(identity as Map<String, dynamic>),
      installedAt: DateTime.parse(installedAt),
      files: files,
    );
  }
}

/// What a manifest key holds (design 4.7).
sealed class StoredManifest {
  const StoredManifest(this.installationId, this.raw);

  /// The id from the key it is stored under.
  final String installationId;

  /// The stored value, as written.
  final String raw;
}

/// A manifest of this release.
final class OwnManifest extends StoredManifest {
  const OwnManifest(super.installationId, super.raw, this.manifest);

  final InstallationManifest manifest;
}

/// A later release's manifest: an unknown `schema` or `role` with the shape
/// every manifest shares. Kept byte for byte; never activated, listed or
/// removed; its artifacts block install and uninstall.
final class ForeignManifest extends StoredManifest {
  const ForeignManifest(
    super.installationId,
    super.raw, {
    required this.artifacts,
  });

  /// Every artifact its files name.
  final List<String> artifacts;
}

/// Anything else: unreadable, or breaking the path grammar. Removed.
final class CorruptManifest extends StoredManifest {
  const CorruptManifest(super.installationId, super.raw, this.reason);

  final String reason;
}

/// Classifies [raw], stored under [installationId].
StoredManifest classifyManifest(String installationId, String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return CorruptManifest(installationId, raw, 'not JSON');
  }
  if (decoded is! Map<String, dynamic>) {
    return CorruptManifest(installationId, raw, 'not an object');
  }
  final shared = _sharedShape(decoded, installationId);
  if (shared == null) {
    return CorruptManifest(installationId, raw, 'not of the manifest shape');
  }
  final schema = decoded['schema'] as int;
  // Only a later schema is a later release's: 0 or below never was one.
  if (schema < manifestSchema) {
    return CorruptManifest(installationId, raw, 'schema $schema');
  }
  final known =
      schema == manifestSchema &&
      knownManifestRoles.contains(decoded['role']) &&
      shared.artifacts.every((a) => _knownArtifactKinds.contains(_kindOf(a)));
  if (!known) {
    return ForeignManifest(installationId, raw, artifacts: shared.artifacts);
  }
  final manifest = InstallationManifest.tryParse(decoded, installationId);
  if (manifest == null) {
    return CorruptManifest(installationId, raw, 'unreadable schema 1');
  }
  return OwnManifest(installationId, raw, manifest);
}

/// The shape every manifest shares, whatever its schema (4.7): an int
/// `schema` and `rev`, the `installationId` it is stored under, a string
/// `role`, an optional `catalog` object, and `files` whose entries each have
/// a grammar-valid `path` and `artifact` and a string `role`.
({List<String> artifacts})? _sharedShape(
  Map<String, dynamic> json,
  String installationId,
) {
  final files = json['files'];
  final catalog = json['catalog'];
  if (json['schema'] is! int ||
      json['rev'] is! int ||
      json['installationId'] != installationId ||
      json['role'] is! String ||
      (catalog != null && catalog is! Map) ||
      files is! List) {
    return null;
  }
  final artifacts = <String>[];
  for (final file in files) {
    if (file is! Map ||
        file['path'] is! String ||
        !isSafeRelativePath(file['path'] as String) ||
        file['role'] is! String ||
        file['artifact'] is! String ||
        !_isWellFormedKey(file['artifact'] as String)) {
      return null;
    }
    artifacts.add(file['artifact'] as String);
  }
  return (artifacts: artifacts);
}

/// Any `<kind>:<non-empty>` key: the shape a later release's artifact keys
/// share. Only the kinds this release reads are held to [isArtifactKey].
bool _isWellFormedKey(String key) {
  final colon = key.indexOf(':');
  if (colon <= 0 || colon == key.length - 1) return false;
  return RegExp(r'^[a-z][a-zA-Z0-9]*$').hasMatch(key.substring(0, colon)) &&
      (!_knownArtifactKinds.contains(key.substring(0, colon)) ||
          isArtifactKey(key));
}

String _kindOf(String key) => key.substring(0, key.indexOf(':'));

const Set<String> _knownArtifactKinds = {
  'v2',
  'none',
  'legacy',
  'opfs',
  'bundle',
  'app',
  'cache',
};

/// Whether [path] is a safe relative path: `/`-separated, not empty, no
/// empty, `.` or `..` segment, no backslash, no NUL, not absolute.
bool isSafeRelativePath(String path) {
  if (path.isEmpty ||
      path.startsWith('/') ||
      path.contains(r'\') ||
      path.contains('\u0000') ||
      RegExp(r'^[A-Za-z]:').hasMatch(path)) {
    return false;
  }
  for (final segment in path.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') return false;
  }
  return true;
}

/// Whether [key] is an artifact key of a form this release writes or reads
/// (design 4.2):
/// - `v2:<16 hex>/<relative path>`, `none:<16 hex>/<path>`
///   (the 16 hex digits of its id);
/// - `legacy:<relative path>`;
/// - `bundle:<resource name>`;
/// - `app:<absolute path>` (on the web, the URL a `fromFile` names);
/// - `cache:<cache name>|<percent-encoded key>` (B124), `opfs:<relative
///   path>`.
bool isArtifactKey(String key) {
  final colon = key.indexOf(':');
  if (colon <= 0) return false;
  final kind = key.substring(0, colon);
  final rest = key.substring(colon + 1);
  if (rest.isEmpty || rest.contains('\u0000')) return false;
  switch (kind) {
    case 'v2' || 'none':
      final slash = rest.indexOf('/');
      return slash > 0 &&
          RegExp(r'^[0-9a-f]{16}$').hasMatch(rest.substring(0, slash)) &&
          isSafeRelativePath(rest.substring(slash + 1));
    case 'legacy' || 'opfs':
      return isSafeRelativePath(rest);
    case 'bundle':
      // A resource name, or a relative path in the bundle; never `.`/`..`.
      return isSafeRelativePath(rest);
    case 'app':
      // An absolute path natively (POSIX, a drive, UNC or `\\?\`); on the
      // web the absolute URL a `fromFile` names.
      return isAbsoluteAppPath(rest) ||
          RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*://').hasMatch(rest);
    case 'cache':
      // `<cache name>|<percent-encoded key>`.
      final bar = rest.indexOf('|');
      if (bar <= 0 || bar == rest.length - 1) return false;
      // A malformed escape (`%FF`, not UTF-8) throws FormatException, one
      // that is cut short ArgumentError: either is a key of no known form.
      try {
        Uri.decodeComponent(rest.substring(bar + 1));
        return !rest.substring(bar + 1).contains('|');
      } on FormatException {
        return false;
      } on ArgumentError {
        return false;
      }
    default:
      return false;
  }
}

/// Whether [path] is absolute on some platform: POSIX `/…`, a drive
/// `C:\…`/`C:/…`, a UNC `\\server\share\…` or a `\\?\` path.
bool isAbsoluteAppPath(String path) =>
    path.startsWith('/') ||
    RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) ||
    path.startsWith(r'\\');
