import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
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

/// Native: a new source is copied under the name, never an OPFS file kept.
Future<void> clearReplacedWebOpfsFile(
  String filename,
  NetworkSource source, {
  CancelToken? cancelToken,
}) async {}

/// Native: no browser storage to free before a web install.
Future<void> clearReplacedWebBytes(
  String filename,
  String location, {
  CancelToken? cancelToken,
}) async {}
