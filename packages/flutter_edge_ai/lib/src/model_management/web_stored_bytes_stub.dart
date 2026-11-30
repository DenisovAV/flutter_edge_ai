import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// Native: an uninstall deletes core's copy of the file itself, and there is
/// no browser storage to free.
Future<void> deleteWebStoredBytes(
  String id,
  ModelSource source, {
  required Set<String> removing,
  required Iterable<ModelSpec> readers,
}) async {}

/// Native: no browser storage, so no record shares another's stored bytes.
Future<bool> webStoredBytesSharedByAnother(
  String id,
  ModelSource source,
) async => false;
