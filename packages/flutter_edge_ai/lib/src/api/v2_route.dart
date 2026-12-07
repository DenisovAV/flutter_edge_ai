import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show FileExpectation;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// Installs [spec]'s files through install storage v2 when it holds them
/// (native network and asset files, none recorded by 2.8: D2, D3) and
/// returns true: checked against [expected], published, not yet active.
/// Returns false, having done nothing, for a spec that stays on the 2.8
/// path.
///
/// [active] are the active models read before the install; [progress]
/// holds one callback per file of [spec]; [beforeInstalling] runs once the
/// spec is known to install through v2, before anything is written, with
/// the files (by name) that will not be transferred and their sizes.
Future<bool> installedThroughV2(
  ModelSpec spec, {
  required Map<String, FileExpectation> expected,
  required List<ModelSpec> active,
  CancelToken? cancelToken,
  List<void Function(int percent)?> progress = const [],
  Future<void> Function(Map<String, int> ready)? beforeInstalling,
}) async {
  final v2 = ServiceRegistry.instance.v2Storage;
  if (v2 == null) return false;
  final draft = await v2.draftFor(spec);
  if (draft == null) return false;
  if (beforeInstalling != null) {
    await beforeInstalling(await v2.readyFiles(draft));
  }
  await v2.install(
    draft,
    expectedSizes: {
      for (final MapEntry(key: name, value: e) in expected.entries)
        if (e.size case final size?) name: size,
    },
    active: active,
    cancelToken: cancelToken,
    progress: progress,
  );
  return true;
}

/// After [spec] installed on the 2.8 path: an install storage v2
/// installation that listed one of its file names loses it, bytes and
/// reference, so the 2.8 record answers for the name, as a 2.8 install
/// replaces the copy under its name.
Future<void> releaseV2FilesOf(ModelSpec spec) async => ServiceRegistry
    .instance
    .v2Storage
    ?.release({for (final file in spec.files) file.filename});
