/// Installation manifests, `schema: 1` (design 4.4).
///
/// One manifest per installation, keyed by its `installationId`
/// ([installationIdV1]). It names each file the installation uses as an
/// artifact, where the bytes are, with the fingerprint that tells whether the
/// reference still holds. The fields here are those the format needs today;
/// later PRs of 2.9.0 add theirs before the schema is frozen at the release.
library;

export 'package:flutter_edge_ai/src/model_management/installation_state.dart';

import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/src/model_management/host_is_windows.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/installation_state.dart';

/// The manifest schema this release writes and reads.
///
/// Any field added after 2.9.0 is a new schema: this release reads only the
/// fields it knows, and a rewrite of a manifest by it would drop the others.
/// A schema is an integer of at most 15 digits, given once.
const int manifestSchema = 1;

/// The roles this release knows. A manifest of another role is foreign.
const Set<String> knownManifestRoles = {
  'inference',
  'embedding',
  'stt',
  'tts',
  'decision',
  'custom',
  'imageGen',
};

/// The states a schema-1 manifest records, frozen with [manifestSchema]: a
/// release that adds one writes a new schema, so this release classifies
/// its manifests as foreign instead of corrupt.
/// [InstallationState.legacy] is the listing's, never written.
const Set<InstallationState> _persistedStates = {
  InstallationState.installed,
  InstallationState.damaged,
};

/// One file an installation uses.
final class ManifestFile {
  ManifestFile({
    required this.path,
    required this.role,
    required this.required,
    required Map<String, Object?> source,
    required this.artifact,
    required this.sizeBytes,
    this.sha256,
  }) : source = Map.unmodifiable(_integersOnly(source, 'source'));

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
  /// Unmodifiable, shallowly: a nested value is the one decoded.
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

  /// The file in [json], or why it is not one: the failing field.
  static ({ManifestFile? file, String? reason}) _parse(Object? json) {
    ({ManifestFile? file, String? reason}) bad(String field) =>
        (file: null, reason: field);
    if (json is! Map<String, dynamic>) return bad('not an object');
    final path = json['path'];
    final role = json['role'];
    final required = json['required'];
    final source = json['source'];
    final artifact = json['artifact'];
    final size = json['sizeBytes'];
    final sha = json['sha256'];
    if (path is! String) return bad('path');
    if (relativePathProblem(path) case final why?) return bad('path ($why)');
    if (role is! String || role.isEmpty) return bad('role');
    if (required is! bool) return bad('required');
    if (source is! Map<String, dynamic> || source['type'] is! String) {
      return bad('source');
    }
    if (artifact is! String) return bad('artifact');
    if (artifactKeyProblem(artifact) case final why?) {
      return bad('artifact ($why)');
    }
    if (size is! int || size < 0) return bad('sizeBytes');
    if (sha != null && (sha is! String || !_sha256Shape.hasMatch(sha))) {
      return bad('sha256');
    }
    return (
      file: ManifestFile(
        path: path,
        role: role,
        required: required,
        source: source,
        artifact: artifact,
        sizeBytes: size,
        sha256: sha as String?,
      ),
      reason: null,
    );
  }
}

/// A manifest of this release.
final class InstallationManifest {
  InstallationManifest({
    required this.installationId,
    required this.role,
    required this.displayName,
    required this.state,
    required this.rev,
    required Map<String, Object?>? identity,
    required this.installedAt,
    required List<ManifestFile> files,
    required this.catalog,
  }) : assert(
         _persistedStates.contains(state),
         'a manifest records only the states schema 1 froze',
       ),
       identity = identity == null
           ? null
           : Map.unmodifiable(_integersOnly(identity, 'identity')),
       files = List.unmodifiable(files);

  final String installationId;
  final String role;
  final String displayName;
  final InstallationState state;

  /// An obligation on every writer: each write of this manifest raises it.
  /// Nothing in this PR writes or compares it.
  final int rev;

  /// The role-typed identity that rebuilds the spec. Unmodifiable,
  /// shallowly: a nested value is the one decoded.
  final Map<String, Object?>? identity;
  final DateTime installedAt;
  final List<ManifestFile> files;

  /// The catalog a `fromCatalog` install came from (design 13.1): its
  /// `CatalogVariant.catalogName` and variant id. Only that catalog's
  /// provider runs it. Absent for any other install.
  final ({String name, String variant})? catalog;

  /// This manifest with [catalog] instead, its [rev] one more.
  InstallationManifest withCatalog(({String name, String variant})? catalog) =>
      InstallationManifest(
        installationId: installationId,
        role: role,
        displayName: displayName,
        state: state,
        rev: rev + 1,
        identity: identity,
        installedAt: installedAt,
        files: files,
        catalog: catalog,
      );

  Map<String, Object?> toJson() => {
    'schema': manifestSchema,
    'installationId': installationId,
    'role': role,
    'displayName': displayName,
    'state': state.name,
    'rev': rev,
    'identity': identity,
    'installedAt': _utcMillis(installedAt),
    'files': [for (final file in files) file.toJson()],
    if (catalog case (:final name, :final variant))
      'catalog': {'name': name, 'variant': variant},
  };

  String encode() => jsonEncode(toJson());

  /// The manifest in [json], stored under [installationId], or why it is
  /// not a manifest of this release: the failing field. [classifyManifest]
  /// is the entry: it checks the number texts first.
  static ({InstallationManifest? manifest, String? reason}) _parse(
    Map<String, dynamic> json,
    String installationId,
  ) {
    ({InstallationManifest? manifest, String? reason}) bad(String field) =>
        (manifest: null, reason: field);
    if (json['schema'] != manifestSchema) return bad('schema');
    if (json['installationId'] != installationId ||
        !isInstallationId(installationId)) {
      return bad('installationId');
    }
    final role = json['role'];
    final displayName = json['displayName'];
    final stateName = json['state'];
    final rev = json['rev'];
    final identity = json['identity'];
    final installedAt = json['installedAt'];
    final filesJson = json['files'];
    final state = _persistedStates
        .where((s) => s.name == stateName)
        .firstOrNull;
    if (role is! String ||
        !knownManifestRoles.contains(role) ||
        !installationId.startsWith('$role:')) {
      return bad('role');
    }
    if (displayName is! String) return bad('displayName');
    if (state == null) return bad('state');
    if (rev is! int) return bad('rev');
    if (identity != null && identity is! Map<String, dynamic>) {
      return bad('identity');
    }
    if (installedAt is! String) return bad('installedAt');
    if (_utcMillisProblem(installedAt) case final why?) {
      return bad('installedAt ($why)');
    }
    if (filesJson is! List) return bad('files');
    final catalogJson = json['catalog'];
    final ({String name, String variant})? catalog;
    switch (catalogJson) {
      case null:
        catalog = null;
      case {'name': final String name, 'variant': final String variant}
          when catalogJson.length == 2:
        catalog = (name: name, variant: variant);
      default:
        return bad('catalog');
    }
    final files = <ManifestFile>[];
    final paths = <String>{};
    // A `v2:` key names a file in this installation's own directory.
    final ownV2 =
        'v2:${installationId.substring(installationId.indexOf(':') + 1)}/';
    for (final (index, entry) in filesJson.indexed) {
      final (:file, :reason) = ManifestFile._parse(entry);
      if (file == null) return bad('files[$index].$reason');
      if (!paths.add(file.path)) return bad('files[$index].path (twice)');
      if (file.artifact.startsWith('v2:') && !file.artifact.startsWith(ownV2)) {
        return bad('files[$index].artifact (another installation)');
      }
      files.add(file);
    }
    return (
      manifest: InstallationManifest(
        installationId: installationId,
        role: role,
        displayName: displayName,
        state: state,
        rev: rev,
        identity: identity as Map<String, dynamic>?,
        installedAt: DateTime.parse(installedAt),
        files: files,
        catalog: catalog,
      ),
      reason: null,
    );
  }
}

final RegExp _sha256Shape = RegExp(r'^[0-9a-f]{64}$');

/// [time] as schema 1 writes it: UTC, to the millisecond, with `Z`. The VM
/// would write microseconds, which dart2js cannot hold.
String _utcMillis(DateTime time) => DateTime.fromMillisecondsSinceEpoch(
  time.millisecondsSinceEpoch,
  isUtc: true,
).toIso8601String();

/// Why [text] is not a time in exactly the form [_utcMillis] writes, or
/// null when it is: only that form reads back byte for byte on every
/// compiler. An offset, a local time, a date alone, another precision or an
/// out-of-range field (`2026-13-01`, which `DateTime.parse` rolls over) are
/// refused.
String? _utcMillisProblem(String text) {
  if (!_dateAndTime.hasMatch(text)) return 'not a date and time';
  if (!text.endsWith('Z')) return 'not UTC: an offset or a local time';
  if (!_utcMillisShape.hasMatch(text)) return 'not to the millisecond';
  final time = DateTime.tryParse(text);
  if (time == null || _utcMillis(time) != text) return 'not a real date';
  return null;
}

final RegExp _dateAndTime = RegExp(
  r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}',
);

final RegExp _utcMillisShape = RegExp(
  r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$',
);

/// [value], refused with [ArgumentError] when it holds, at any depth, a
/// number schema 1 cannot read back alike on every compiler: one that is not
/// an integer, of more than 15 digits, or -0. The error's name is the key
/// path ([name], then `.key` and `[index]`).
T _integersOnly<T extends Object>(T value, String name) {
  void check(Object? v, String path) {
    switch (v) {
      case num() when v is! int:
        throw ArgumentError.value(v, path, 'schema 1 holds integers only');
      case num() when v.abs() > _maxIntegerOf15Digits:
        throw ArgumentError.value(v, path, 'more than 15 digits');
      case num() when v == 0 && v.isNegative:
        // Under dart2js -0.0 is an int; it would be written -0.
        throw ArgumentError.value(v, path, 'is -0');
      case Map():
        for (final MapEntry(:key, value: item) in v.entries) {
          check(item, '$path.$key');
        }
      case List():
        for (final (index, item) in v.indexed) {
          check(item, '$path[$index]');
        }
    }
  }

  check(value, name);
  return value;
}

const int _maxIntegerOf15Digits = 999999999999999;

/// The first number in [raw], a JSON text `jsonDecode` has read, that is
/// not written as an integer schema 1 holds ([_isIntegerText]), as
/// `<key path> (<token>: <why>)`; null when there is none. Schema 1 holds
/// integers only, and dart2js reads `1.0` as the int 1 where the VM reads a
/// double: the text decides, so every platform reads a manifest alike.
String? _numberProblem(String raw) {
  var i = 0;
  void skipSpace() {
    while (i < raw.length && ' \t\r\n'.contains(raw[i])) {
      i++;
    }
  }

  String readString() {
    // At the opening quote: to past the closing one, past escapes.
    final start = i;
    i++;
    while (i < raw.length && raw[i] != '"') {
      i += raw[i] == r'\' ? 2 : 1;
    }
    i++;
    return raw.substring(start, i);
  }

  String? value(String path) {
    skipSpace();
    final c = raw[i];
    if (c == '{') {
      i++;
      skipSpace();
      if (raw[i] == '}') {
        i++;
        return null;
      }
      while (true) {
        skipSpace();
        final key = jsonDecode(readString()) as String;
        skipSpace();
        i++; // :
        final problem = value(path.isEmpty ? key : '$path.$key');
        if (problem != null) return problem;
        skipSpace();
        if (raw[i++] == '}') return null;
      }
    }
    if (c == '[') {
      i++;
      skipSpace();
      if (raw[i] == ']') {
        i++;
        return null;
      }
      for (var index = 0; ; index++) {
        final problem = value('$path[$index]');
        if (problem != null) return problem;
        skipSpace();
        if (raw[i++] == ']') return null;
      }
    }
    if (c == '"') {
      readString();
      return null;
    }
    final start = i;
    while (i < raw.length && '-+.eE0123456789truefalsn'.contains(raw[i])) {
      i++;
    }
    final token = raw.substring(start, i);
    if (c != '-' && (c.codeUnitAt(0) < 0x30 || c.codeUnitAt(0) > 0x39)) {
      return null; // true, false or null
    }
    if (_isIntegerText(token)) return null;
    return '$path ($token: ${_whyNotInteger(token)})';
  }

  return value('');
}

String _whyNotInteger(String token) {
  if (token.contains('.')) return "has '.'";
  if (token.contains('e') || token.contains('E')) return "has 'e'";
  if (token == '-0') return 'is -0';
  return 'more than 15 digits';
}

/// Whether [token], a JSON number's text, is written as an integer every
/// compiler reads exactly: no `.`, `e` or `E`, at most 15 digits (dart2js
/// holds integers exactly only below 2^53), and not `-0` (the VM reads it as
/// the int 0, dart2js as the double -0.0).
bool _isIntegerText(String? token) =>
    token != null && _integerText.hasMatch(token);

final RegExp _integerText = RegExp(r'^(0|-?[1-9][0-9]{0,14})$');

/// The text of each number [key] holds at the top level of the JSON object
/// [raw], one per occurrence of the key (a repeated key is refused by the
/// caller: `jsonDecode` keeps the last one silently). Only `schema` is
/// checked for repeats: it is the one key read before the schema is known;
/// a repeat of any other key is schema 1's to decide, and `jsonDecode` keeps
/// its last value as every compiler does. The value read decides
/// only after the text does: dart2js reads `2.0` as the int 2.
List<String> _topLevelNumberTexts(String raw, String key) {
  final texts = <String>[];
  var depth = 0;
  var i = 0;
  while (i < raw.length) {
    final c = raw[i];
    if (c == '"') {
      final start = i;
      i++;
      while (i < raw.length && raw[i] != '"') {
        i += raw[i] == r'\' ? 2 : 1;
      }
      i++;
      if (depth == 1 && _isKey(raw.substring(start, i), key)) {
        var j = i;
        while (j < raw.length && ' \t\r\n'.contains(raw[j])) {
          j++;
        }
        if (j >= raw.length || raw[j] != ':') continue;
        j++;
        while (j < raw.length && ' \t\r\n'.contains(raw[j])) {
          j++;
        }
        final from = j;
        while (j < raw.length && '-+.eE0123456789'.contains(raw[j])) {
          j++;
        }
        texts.add(raw.substring(from, j));
      }
    } else {
      if (c == '{' || c == '[') depth++;
      if (c == '}' || c == ']') depth--;
      i++;
    }
  }
  return texts;
}

/// Whether [token], a JSON string's text with its quotes, names [key]: as
/// decoded, so an escaped spelling (`"sch\u0065ma"`) is the same key, as it
/// is to `jsonDecode`.
bool _isKey(String token, String key) => token.contains(r'\')
    ? (jsonDecode(token) as String) == key
    : token == '"$key"';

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

/// A later release's manifest: a `schema` above [manifestSchema], or schema 1
/// with a role or an artifact kind this release does not know, in the shape
/// protecting it needs (an int `schema`, an `installationId` equal to its key,
/// of the id shape and prefixed by its `role`, and `files[].artifact` of the
/// `<kind>:<value>` form). Kept byte for byte: `ManifestStore` refuses to put
/// or delete it. What else protects it comes with later PRs.
final class ForeignManifest extends StoredManifest {
  ForeignManifest(
    super.installationId,
    super.raw, {
    required List<String> artifacts,
  }) : artifacts = List.unmodifiable(artifacts);

  /// Every artifact its files name.
  final List<String> artifacts;
}

/// Anything else under a manifest key: not JSON, not the shape above, schema
/// 0 or below, or a schema-1 manifest this release cannot read ([reason]
/// names the field). Its removal comes with a later PR.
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
  final shape = _sharedShape(decoded, raw, installationId);
  final artifacts = shape.artifacts;
  if (artifacts == null) {
    return CorruptManifest(installationId, raw, 'shape: ${shape.reason}');
  }
  final schema = decoded['schema'] as int;
  // Only a later schema is a later release's: 0 or below never was one.
  if (schema < manifestSchema) {
    return CorruptManifest(installationId, raw, 'schema $schema');
  }
  final known =
      schema == manifestSchema &&
      knownManifestRoles.contains(decoded['role']) &&
      artifacts.every((a) => _knownArtifactKinds.contains(_kindOf(a)));
  if (!known) {
    return ForeignManifest(installationId, raw, artifacts: artifacts);
  }
  if (_numberProblem(raw) case final problem?) {
    return CorruptManifest(installationId, raw, 'schema 1: $problem');
  }
  final (:manifest, :reason) = InstallationManifest._parse(
    decoded,
    installationId,
  );
  if (manifest == null) {
    return CorruptManifest(installationId, raw, 'schema 1: $reason');
  }
  return OwnManifest(installationId, raw, manifest);
}

/// What protecting a manifest of any schema needs (4.7): an int `schema`,
/// the `installationId` it is stored under, of the id shape and prefixed by
/// its string `role`, and `files` whose entries each name an `artifact` of
/// the `<kind>:<value>` form. A later schema's own rules (rev, paths, its
/// kinds' grammar) are its own; schema 1's are checked by
/// `InstallationManifest._parse`. Null artifacts with the failing field
/// otherwise.
({List<String>? artifacts, String? reason}) _sharedShape(
  Map<String, dynamic> json,
  String raw,
  String installationId,
) {
  ({List<String>? artifacts, String? reason}) bad(String field) =>
      (artifacts: null, reason: field);
  final role = json['role'];
  final files = json['files'];
  final schemaTexts = _topLevelNumberTexts(raw, 'schema');
  if (json['schema'] is! int ||
      schemaTexts.length != 1 ||
      !_isIntegerText(schemaTexts.single)) {
    return bad('schema');
  }
  if (json['installationId'] != installationId ||
      !isInstallationId(installationId)) {
    return bad('installationId');
  }
  if (role is! String || !installationId.startsWith('$role:')) {
    return bad('role');
  }
  if (files is! List) return bad('files');
  final artifacts = <String>[];
  for (final (index, file) in files.indexed) {
    if (file is! Map ||
        file['artifact'] is! String ||
        !_anyKindKey.hasMatch(file['artifact'] as String)) {
      return bad('files[$index].artifact');
    }
    artifacts.add(file['artifact'] as String);
  }
  return (artifacts: artifacts, reason: null);
}

/// `<kind>:<value>`: the form an artifact key of any release has.
final RegExp _anyKindKey = RegExp(r'^[a-z][a-zA-Z0-9]*:.+$', dotAll: true);

String _kindOf(String key) => key.substring(0, key.indexOf(':'));

const Set<String> _knownArtifactKinds = {'v2'};

/// Whether [path] is a safe relative path ([relativePathProblem]).
bool isSafeRelativePath(String path) => relativePathProblem(path) == null;

/// Why [path] is not a safe relative path, or null when it is one:
/// `/`-separated, not empty, not absolute, no backslash, no control
/// character (U+0000 to U+001F), no segment empty, `.` or `..`; and on
/// Windows ([windowsPaths]) every segment a name Windows can hold: none of
/// `:*?"<>|`, no reserved device name (CON, PRN, AUX, NUL, COM1-9, LPT1-9,
/// `CONIN$`, `CONOUT$`, in any case, with or without an extension), no
/// trailing dot or space. A manifest never leaves the device it was written
/// on, so elsewhere a name 2.8 could write (`gemma:2b.litertlm`) is held.
String? relativePathProblem(String path) {
  if (path.isEmpty) return 'empty';
  if (path.startsWith('/')) return 'absolute';
  if (path.contains(r'\')) return 'a backslash';
  if (_control.firstMatch(path) case final match?) {
    final code = match[0]!.codeUnitAt(0).toRadixString(16).toUpperCase();
    return 'a control character U+${code.padLeft(4, '0')}';
  }
  for (final segment in path.split('/')) {
    if (_segmentProblem(segment) case final why?) {
      return 'segment "$segment": $why';
    }
  }
  return null;
}

final RegExp _control = RegExp('[\u0000-\u001F]');

String? _segmentProblem(String segment) {
  if (segment.isEmpty) return 'empty';
  if (segment == '.' || segment == '..') return '"." or ".."';
  if (!windowsPaths) return null;
  if (_windowsForbidden.firstMatch(segment) case final match?) {
    return 'invalid character "${match[0]}"';
  }
  if (_windowsDevice.hasMatch(segment)) return 'reserved device name';
  if (segment.endsWith('.') || segment.endsWith(' ')) {
    return 'trailing dot or space';
  }
  return null;
}

/// Whether manifest paths follow Windows' naming rules: on a Windows host.
bool get windowsPaths => debugWindowsPaths ?? hostIsWindows;

/// Set by a test to check Windows' rules on another host; null: the host's.
@visibleForTesting
bool? debugWindowsPaths;

final RegExp _windowsForbidden = RegExp(r'[:*?"<>|]');

final RegExp _windowsDevice = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9]|conin\$|conout\$)(\..*)?$',
  caseSensitive: false,
);

/// Whether [key] is an artifact key of a form this release writes or reads
/// (design 4.2): `v2:<16 hex>/<relative path>`, the 16 hex digits of the
/// installation's id. Later PRs add the kinds they write (`app:` for a
/// `fromFile` file comes with PR 2c).
bool isArtifactKey(String key) => artifactKeyProblem(key) == null;

/// Why [key] is not an artifact key of a form this release reads
/// ([isArtifactKey]), or null when it is one.
String? artifactKeyProblem(String key) {
  if (!key.startsWith('v2:')) return 'not a v2: key';
  final rest = key.substring('v2:'.length);
  final slash = rest.indexOf('/');
  if (slash < 0 || !_digest.hasMatch(rest.substring(0, slash))) {
    return 'no 16 hex installation digest';
  }
  if (relativePathProblem(rest.substring(slash + 1)) case final why?) {
    return 'path: $why';
  }
  return null;
}

final RegExp _digest = RegExp(r'^[0-9a-f]{16}$');
