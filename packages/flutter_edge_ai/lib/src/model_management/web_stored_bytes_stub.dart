import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Native: an uninstall deletes core's copy of the file itself, and there is
/// no browser storage to free.
Future<void> deleteWebStoredBytes(
  ModelInfo record, {
  required Set<String> removing,
  required Iterable<ModelSpec> readers,
}) async {}
