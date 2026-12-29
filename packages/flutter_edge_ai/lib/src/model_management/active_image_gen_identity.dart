import 'dart:convert';

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/types/model_file_role.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';

/// The active image generation model's identity (design 12.3), in the
/// embedder's form (`ActiveEmbeddingIdentityRecord`): one versioned JSON
/// record, with its files' fields as a list because the role has any number
/// of files.
///
/// An installation of install storage v2 is recorded by [installationId]
/// alone: its files and their roles are its manifest's, as for TTS. A model
/// the 2.8 path installed (`fromFile`, `fromBundled`, the web) records each
/// file's name, source and role.
final class ActiveImageGenIdentityRecord {
  static const int schemaVersion = 1;

  const ActiveImageGenIdentityRecord._({
    required this.name,
    required this.files,
    this.installationId,
    this.variantId,
    this.catalogName,
  });

  /// [spec]'s record; [installationId] when an installation holds its files.
  factory ActiveImageGenIdentityRecord.fromSpec(
    ImageGenModelSpec spec, {
    String? installationId,
  }) => ActiveImageGenIdentityRecord._(
    name: spec.name,
    files: installationId != null
        ? const []
        : [
            for (final f in spec.files)
              (filename: f.filename, source: f.source, role: f.role),
          ],
    installationId: installationId,
    variantId: spec.variantId,
    catalogName: spec.catalogName,
  );

  final String name;

  /// Empty when [installationId] is set.
  final List<({String filename, ModelSource source, ModelFileRole? role})>
  files;

  final String? installationId;
  final String? variantId;
  final String? catalogName;

  String encode() => jsonEncode(<String, Object?>{
    'schemaVersion': schemaVersion,
    'name': name,
    'installationId': ?installationId,
    if (installationId == null)
      'files': [
        for (final f in files)
          {
            'filename': f.filename,
            'source': f.source.encode(),
            'role': ?f.role?.name,
          },
      ],
    'variantId': ?variantId,
    'catalogName': ?catalogName,
  });

  /// The record [encoded] stands for, or — when it is refused — why. Nothing
  /// stored ([encoded] null) is neither a record nor a rejection.
  static ({ActiveImageGenIdentityRecord? record, String? rejection}) decode(
    String? encoded,
  ) {
    ({ActiveImageGenIdentityRecord? record, String? rejection}) refuse(
      String why,
    ) => (record: null, rejection: why);
    if (encoded == null) return (record: null, rejection: null);
    try {
      final value = jsonDecode(encoded);
      if (value is! Map<String, dynamic>) {
        return refuse('it is not a JSON object');
      }
      if (value['schemaVersion'] != schemaVersion) {
        return refuse(
          'its schema version ${schemaVersionForLog(value['schemaVersion'])} '
          'is not one this '
          'version reads ($schemaVersion)',
        );
      }
      final name = value['name'];
      final installationId = value['installationId'];
      final variantId = value['variantId'];
      final catalogName = value['catalogName'];
      if (name is! String ||
          name.isEmpty ||
          installationId is! String? ||
          variantId is! String? ||
          catalogName is! String?) {
        return refuse('it is missing fields, or has fields of the wrong type');
      }
      final files =
          <({String filename, ModelSource source, ModelFileRole? role})>[];
      if (installationId == null) {
        final list = value['files'];
        if (list is! List || list.isEmpty) {
          return refuse('it names neither an installation nor files');
        }
        for (final entry in list) {
          if (entry is! Map<String, dynamic>) {
            return refuse('a file is not an object');
          }
          final filename = entry['filename'];
          final source = entry['source'];
          final role = entry['role'];
          if (filename is! String || source is! String || role is! String?) {
            return refuse(
              'a file has missing fields or fields of the wrong type',
            );
          }
          FileNameUtils.validatePortableFileNameSegment(
            filename,
            parameterName: 'filename',
          );
          final decoded = ModelSource.tryDecode(source);
          if (decoded == null) {
            return refuse('it names a source this version cannot decode');
          }
          files.add((
            filename: filename,
            source: decoded,
            role: role == null ? null : ModelFileRole(role),
          ));
        }
      }
      return (
        record: ActiveImageGenIdentityRecord._(
          name: name,
          files: files,
          installationId: installationId,
          variantId: variantId,
          catalogName: catalogName,
        ),
        rejection: null,
      );
    } on FormatException catch (e) {
      return refuse(decodeFailureForLog(e));
    } on ArgumentError catch (e) {
      return refuse('it names an unsafe file name (${e.message})');
    }
  }

  /// [decode]'s record, or null.
  static ActiveImageGenIdentityRecord? tryDecode(String? encoded) =>
      decode(encoded).record;
}
