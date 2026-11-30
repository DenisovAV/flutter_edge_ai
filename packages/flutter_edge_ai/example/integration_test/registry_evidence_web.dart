// Evidence for the model registry from a browser run (model_registry/README.md,
// "Evidence"). The native recorder, registry_evidence.dart, names a build by
// the sha256 of the installed file; the web has no file to hash (the bytes
// live in the browser's Cache API or OPFS, and hashing a multi-GB model there
// is not practical), so a web line names its build by how it was installed:
// every file of the active model came from that variant's catalog URL, pinned
// to a Hugging Face commit (`installModelFromCatalog`, `fromCatalog`). The spec
// alone is not enough: an install finds a file already recorded under the same
// name and reuses it, whatever URL it came from, so the line also requires each
// file's install record (the source its download saved) to be that pinned URL.
//
//   FEA_EVIDENCE v2 {"variant":"gemma-4-e2b-it/web-gpu","host":"web",
//     "backend":"gpu","check":"text","pinned_by":"catalog_url"}
//
// `registry.dart evidence` accepts such a line only for the web host and
// refuses one without `pinned_by`, so a web run never stands in for a native
// one. Call this only after a check's expectations have passed.

import 'dart:convert';

import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
// ignore: implementation_imports — reads the install record a download saved
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:integration_test/integration_test.dart';

/// The response-data key the lines also go under: under `flutter drive` a
/// browser's `print` reaches only its console, so the drivers in
/// test_driver/ print these on the host, where the run's log has them.
const webEvidenceKey = 'fea_evidence';

void _emit(String line) {
  print(line);
  final binding = WidgetsBinding.instance;
  if (binding is IntegrationTestWidgetsFlutterBinding) {
    final data = binding.reportData ??= <String, dynamic>{};
    ((data[webEvidenceKey] ??= <String>[]) as List).add(line);
  }
}

/// What a web line says names its build; `webFileCheck` in
/// tool/model_registry/lib/evidence.dart.
const webPinnedBy = 'catalog_url';

/// Records that [check] passed on [variant] in this browser, run on
/// [backend] (the backend the model reports; null prints FEA_EVIDENCE_SKIP).
/// [installed] is the active spec (`FlutterEdgeAi.activeModelSpec`,
/// `activeEmbedderSpec`): it counts only when its files are exactly the
/// variant's, each from its pinned catalog URL, and each file's install
/// record says it was downloaded from that URL. A file staged on a local
/// server, installed from any other URL, or reused from an earlier install
/// under the same name prints FEA_EVIDENCE_SKIP.
Future<void> recordWebCatalogEvidence(
  CatalogVariant variant, {
  required ModelSpec? installed,
  required PreferredBackend? backend,
  required String check,
}) async {
  final reason = webEvidenceProblem(
    variant,
    installed,
    backend,
    recorded: await recordedSourceUrls(installed),
  );
  if (reason != null) {
    _emit(
      'FEA_EVIDENCE_SKIP ${jsonEncode({'variant': variant.id, 'check': check, 'reason': reason})}',
    );
    return;
  }
  _emit(
    'FEA_EVIDENCE v2 ${jsonEncode({'variant': variant.id, 'host': 'web', 'backend': backend!.name, 'check': check, 'pinned_by': webPinnedBy})}',
  );
}

/// The URL each file of [installed] was downloaded from, by file name, as
/// its install record holds it; null for a file with no record or a record
/// of another source.
Future<Map<String, String?>> recordedSourceUrls(ModelSpec? installed) async {
  final repository = ServiceRegistry.instance.modelRepository;
  return {
    for (final file in installed?.files ?? const <ModelFile>[])
      file.filename: switch ((await repository.loadModel(
        file.filename,
      ))?.source) {
        NetworkSource(:final url) => url,
        _ => null,
      },
  };
}

/// Why a web run of [variant] is not evidence, or null when it is: no
/// [backend], nothing [installed], a backend the variant is not offered on
/// here (a withheld variant is offered on none), files that are not the
/// variant's pinned catalog URLs, or a file whose install record
/// ([recorded], by file name) names another URL — bytes an earlier install
/// left under the same name.
String? webEvidenceProblem(
  CatalogVariant variant,
  ModelSpec? installed,
  PreferredBackend? backend, {
  required Map<String, String?> recorded,
}) {
  if (backend == null) return 'the model reports no backend';
  if (installed == null) return 'no active model';
  if (!variant.backendsHere.contains(backend)) {
    return 'not offered on ${backend.name} here (withheld or refused)';
  }
  final urls = <String>{
    for (final file in installed.files)
      switch (file.source) {
        NetworkSource(:final url) => url,
        final other => '${other.runtimeType}',
      },
  };
  final pinned = {for (final file in variant.files) file.url};
  if (urls.length != installed.files.length ||
      urls.length != pinned.length ||
      !urls.containsAll(pinned)) {
    return 'not installed from the pinned catalog URLs of ${variant.id} '
        '(installed from ${urls.join(', ')})';
  }
  for (final file in installed.files) {
    final from = recorded[file.filename];
    final pinnedUrl = (file.source as NetworkSource).url;
    if (from != pinnedUrl) {
      return from == null
          ? 'no install record of ${file.filename} from its pinned URL'
          : '${file.filename} holds the bytes of an earlier install from '
                '$from, not $pinnedUrl';
    }
  }
  return null;
}
