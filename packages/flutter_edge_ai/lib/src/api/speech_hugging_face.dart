// What installStt().fromHuggingFace and installTts().fromHuggingFace share:
// the repo id as the app may paste it, the resolution, and the catalog
// variant whose files it names.

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver_registry.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show edgeAiLog;

/// [repo] as `org/name`: trimmed, a pasted `https://huggingface.co/<repo>`
/// (or `huggingface.co/<repo>`) URL reduced to its repo, a trailing `/`
/// dropped. Throws [ArgumentError] for anything else, naming the form
/// expected.
String huggingFaceRepoOf(String repo) {
  var id = repo.trim();
  for (final prefix in const [
    'https://huggingface.co/',
    'http://huggingface.co/',
    'huggingface.co/',
  ]) {
    if (id.toLowerCase().startsWith(prefix)) id = id.substring(prefix.length);
  }
  while (id.endsWith('/')) {
    id = id.substring(0, id.length - 1);
  }
  final parts = id.split('/');
  if (parts.length != 2 || parts.any((p) => p.trim().isEmpty)) {
    throw ArgumentError.value(
      repo,
      'repo',
      'must be a Hugging Face repo id "org/name" (or its '
          'https://huggingface.co/org/name URL)',
    );
  }
  return id;
}

/// [repo] resolved for an install of [type] by the registered resolvers,
/// and the catalog variant whose files are exactly the resolved ones, when
/// a registered catalog has it ([FlutterEdgeAi.catalog]): that one installs
/// as `fromCatalog` of it does. [install] names the install that takes any
/// repo, for the refusals. Throws [StateError], before anything downloads,
/// when no resolver of [type] is registered (naming that) or none knows
/// [repo]; the resolver's own errors as it throws them.
Future<({ResolvedHfModel model, CatalogVariant? variant})> resolveSpeechRepo(
  String repo, {
  required ModelManagementType type,
  required String? token,
  required CancelToken? cancelToken,
  required String install,
}) async {
  final registry = HuggingFaceResolverRegistry.instance;
  if (!registry.registered.any((r) => r.type == type)) {
    throw StateError(
      'No ${type.name.toUpperCase()} backend that resolves Hugging Face '
      'repos is registered: pass one to FlutterEdgeAi.initialize (the '
      'flutter_edge_ai_speech backends resolve their catalog\'s repos), or '
      'install "$repo" with $install.',
    );
  }
  if (registry.findFor(repo, type: type) == null) {
    throw StateError(
      'No registered ${type.name.toUpperCase()} backend resolves "$repo" '
      '(they resolve their catalog\'s repos): install it with $install.',
    );
  }
  final model = await FlutterEdgeAi.resolveHuggingFace(
    repo,
    type: type,
    token: token,
  );
  // The resolution itself takes no cancel token: stop before downloading.
  cancelToken?.throwIfCancelled();
  final urls = {
    for (final f in model.files ?? const <ResolvedHfFile>[]) f.url,
    model.url,
  };
  final variant = [
    for (final m in FlutterEdgeAi.catalog.models)
      for (final v in m.variants)
        if ((type == ModelManagementType.stt
                ? v is SttVariant
                : v is TtsVariant) &&
            v.files.length == urls.length &&
            v.files.every((f) => urls.contains(f.url)))
          v,
  ].firstOrNull;
  if (variant == null) {
    for (final note in model.notes) {
      edgeAiLog('ℹ️  Hugging Face ($repo): $note');
    }
  }
  return (model: model, variant: variant);
}

/// Says which catalog [variant] the Hugging Face repo [repo] installs, once
/// the builder has checked it: in release builds too, since which build a
/// repo installs is the app's to know.
void sayResolvedVariant(String repo, CatalogVariant variant) {
  // ignore: avoid_print
  print(
    '[flutter_edge_ai] Hugging Face "$repo": installing the catalog variant '
    '${variant.id}.',
  );
}
