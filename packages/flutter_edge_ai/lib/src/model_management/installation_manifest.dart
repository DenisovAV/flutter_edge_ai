/// Installation manifests, `schema: 1` (design 4.4, trimmed in r21).
///
/// One manifest per installation, keyed by its `installationId`
/// ([installationIdV1]). It names each file the installation uses as an
/// artifact, where the bytes are, with the fingerprint that tells whether the
/// reference still holds.
///
/// In 2.9.0's first PR the manifests are bookkeeping: they follow every
/// install and removal of the four old roles, which still write their files
/// into the legacy storage root with a 2.8 flat record, and nothing reads them
/// for a decision yet.
library;

import 'dart:convert';

import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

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
  /// Installed by this release, or adopted from an active identity.
  installed,

  /// Adopted from a 2.8 record no active identity names: listed and
  /// uninstallable, never activated by id.
  legacy,

  /// A required reference failed its fingerprint and was detached. Never
  /// activated; a reinstall of the same id repairs it.
  damaged,

  /// A durable removal runs on it (PR 2).
  removing,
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
    this.record,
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

  /// The 2.8 record, byte for byte as decoded, on every adopted
  /// installation: a lost record write is rebuilt from it.
  final Map<String, Object?>? record;

  Map<String, Object?> toJson() => {
    'path': path,
    'role': role,
    'required': required,
    'source': source,
    'artifact': artifact,
    'sizeBytes': sizeBytes,
    'sha256': ?sha256,
    'record': ?record,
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
    final record = json['record'];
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
        (sha != null && sha is! String) ||
        (record != null && !_isReadableRecord(record, path))) {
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
      record: record == null ? null : Map.unmodifiable(record as Map),
    );
  }

  /// A record image this release can rebuild a 2.8 record from: the record
  /// [path] names, readable by [ModelInfo.fromJson].
  static bool _isReadableRecord(Object record, String path) {
    if (record is! Map<String, dynamic> || record['id'] != path) return false;
    try {
      ModelInfo.fromJson(record);
      return true;
    } on Object {
      return false;
    }
  }

  ManifestFile copyWith({int? sizeBytes, Map<String, Object?>? record}) =>
      ManifestFile(
        path: path,
        role: role,
        required: required,
        source: source,
        artifact: artifact,
        sizeBytes: sizeBytes ?? this.sizeBytes,
        sha256: sha256,
        record: record ?? this.record,
      );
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
    this.publishedBy,
    this.catalog,
    this.ownsDirectory,
    List<String>? legacyHolderFor,
  }) : files = List.unmodifiable(files),
       legacyHolderFor = legacyHolderFor == null
           ? null
           : List.unmodifiable(legacyHolderFor);

  final String installationId;
  final String role;
  final String displayName;
  final InstallationState state;

  /// Raised by every write of this manifest.
  final int rev;

  /// Present only when a journaled install published the manifest (PR 2c).
  final String? publishedBy;
  final CatalogPin? catalog;

  /// The role-typed identity that rebuilds the spec, or null for an adopted
  /// record no identity names.
  final Map<String, Object?>? identity;
  final DateTime installedAt;
  final List<ManifestFile> files;

  /// The directory an adopted ORT-GenAI installation owns.
  final String? ownsDirectory;

  /// The installations a legacy holder keeps a companion for (Q4).
  final List<String>? legacyHolderFor;

  /// Whether this manifest adopted 2.8 records no identity named, as a
  /// `legacy` manifest or one damaged since (Q4 holders aside): what an exact
  /// manifest of the same files replaces, and what a directory's new member
  /// joins.
  bool get adopted => identity == null && legacyHolderFor == null;

  Map<String, Object?> toJson() => {
    'schema': manifestSchema,
    'installationId': installationId,
    'role': role,
    'displayName': displayName,
    'state': state.name,
    'rev': rev,
    'publishedBy': ?publishedBy,
    'catalog': ?catalog?.toJson(),
    'identity': identity,
    'installedAt': installedAt.toUtc().toIso8601String(),
    'files': [for (final file in files) file.toJson()],
    'ownsDirectory': ?ownsDirectory,
    'legacyHolderFor': ?legacyHolderFor,
  };

  String encode() => jsonEncode(toJson());

  InstallationManifest copyWith({
    InstallationState? state,
    int? rev,
    List<ManifestFile>? files,
    Map<String, Object?>? identity,
  }) => InstallationManifest(
    installationId: installationId,
    role: role,
    displayName: displayName,
    state: state ?? this.state,
    rev: rev ?? this.rev,
    publishedBy: publishedBy,
    catalog: catalog,
    identity: identity ?? this.identity,
    installedAt: installedAt,
    files: files ?? this.files,
    ownsDirectory: ownsDirectory,
    legacyHolderFor: legacyHolderFor,
  );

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
    final publishedBy = json['publishedBy'];
    final catalog = json['catalog'];
    final identity = json['identity'];
    final installedAt = json['installedAt'];
    final filesJson = json['files'];
    final owns = json['ownsDirectory'];
    final holder = json['legacyHolderFor'];
    final state = InstallationState.values
        .where((s) => s.name == stateName)
        .firstOrNull;
    if (role is! String ||
        !knownManifestRoles.contains(role) ||
        !installationId.startsWith('$role:') ||
        displayName is! String ||
        state == null ||
        rev is! int ||
        (publishedBy != null && publishedBy is! String) ||
        (identity != null && identity is! Map<String, dynamic>) ||
        installedAt is! String ||
        DateTime.tryParse(installedAt) == null ||
        filesJson is! List ||
        (owns != null && (owns is! String || !isSafeRelativePath(owns))) ||
        (holder != null &&
            (holder is! List || holder.any((id) => id is! String)))) {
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
      publishedBy: publishedBy as String?,
      catalog: pin,
      identity: identity == null
          ? null
          : Map.unmodifiable(identity as Map<String, dynamic>),
      installedAt: DateTime.parse(installedAt),
      files: files,
      ownsDirectory: owns as String?,
      legacyHolderFor: holder == null ? null : (holder as List).cast<String>(),
    );
  }
}

/// The store marker, written last by migration (10.1). With it present,
/// migration has run to its end on this store.
final class StoreMarker {
  const StoreMarker({required this.schema, required this.steps});

  final int schema;

  /// How many of the migration steps this release knows have run (design
  /// 13 in the PR 1 clarifications): a later PR adds a step to stores PR 1
  /// already marked by raising [migrationSteps]; a store whose marker is
  /// below it runs the steps it lacks.
  final int steps;

  String encode() => jsonEncode({'schema': schema, 'steps': steps});

  static StoreMarker? tryDecode(String? raw) {
    if (raw == null) return null;
    try {
      if (jsonDecode(raw) case {
        'schema': final int schema,
        'steps': final int steps,
      }) {
        return StoreMarker(schema: schema, steps: steps);
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}

/// The migration steps this release runs on a store (see [StoreMarker]):
/// 1, adoption in place of the four old roles (10.1).
const int migrationSteps = 1;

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
/// removed; its artifacts and directory block install and uninstall.
final class ForeignManifest extends StoredManifest {
  const ForeignManifest(
    super.installationId,
    super.raw, {
    required this.artifacts,
    this.ownsDirectory,
  });

  /// Every artifact its files name.
  final List<String> artifacts;
  final String? ownsDirectory;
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
      shared.artifacts.every((a) => _knownArtifactKinds.contains(_kindOf(a))) &&
      !shared.foreignRecords;
  if (!known) {
    return ForeignManifest(
      installationId,
      raw,
      artifacts: shared.artifacts,
      ownsDirectory: shared.ownsDirectory,
    );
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
({List<String> artifacts, String? ownsDirectory, bool foreignRecords})?
_sharedShape(Map<String, dynamic> json, String installationId) {
  final files = json['files'];
  final owns = json['ownsDirectory'];
  final catalog = json['catalog'];
  if (json['schema'] is! int ||
      json['rev'] is! int ||
      json['installationId'] != installationId ||
      json['role'] is! String ||
      (catalog != null && catalog is! Map) ||
      files is! List ||
      (owns != null && (owns is! String || !isSafeRelativePath(owns)))) {
    return null;
  }
  final artifacts = <String>[];
  var foreignRecords = false;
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
    // A record image of a type or source type this release does not know
    // is a later release's (#910's rule for the flat records).
    final record = file['record'];
    if (record is Map<String, dynamic> &&
        ModelInfo.isForeignRecord(record, file['path'] as String)) {
      foreignRecords = true;
    }
  }
  return (
    artifacts: artifacts,
    ownsDirectory: owns as String?,
    foreignRecords: foreignRecords,
  );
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

/// The directory of an installation under the v2 root's `installs/`, and
/// the prefix of its `v2:`/`none:` keys: the 16 hex digits of its id, with
/// no role and no `:`, which Windows refuses in a path segment.
String installationDirectoryName(String installationId) =>
    installationId.substring(installationId.indexOf(':') + 1);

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
///   ([installationDirectoryName]);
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
      return !rest.contains('/') || isSafeRelativePath(rest);
    case 'app':
      // An absolute path natively (POSIX, a drive, UNC or `\\?\`); on the
      // web the absolute URL a `fromFile` names.
      return isAbsoluteAppPath(rest) ||
          RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*://').hasMatch(rest);
    case 'cache':
      // `<cache name>|<percent-encoded key>`.
      final bar = rest.indexOf('|');
      if (bar <= 0 || bar == rest.length - 1) return false;
      try {
        Uri.decodeComponent(rest.substring(bar + 1));
        return !rest.substring(bar + 1).contains('|');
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
