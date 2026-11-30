// A catalog install a web recording suite can call evidence: one that this
// run downloaded (registry_evidence_web.dart). Core reuses bytes already on
// the page: an OPFS file is found by its name alone (streaming mode), so a
// file an earlier install left under the same name, from any URL, would pass
// as the pinned one. Before the install, [clearForFreshWebInstall] uninstalls
// the variant's files through the public API, removes any OPFS file of their
// names and any Cache API entry of their URLs, and fails when one is left.
// It does this once per page; a later call for the same variant takes the
// variant's mark off, so only the install that follows can put it back.
// After it, [confirmFreshWebInstall] checks the install stored every file
// again, which only a download does, and marks the variant downloaded.
//
// Web only (dart:js_interop). Call both inside the test body (Rule 6b), the
// first after `FlutterEdgeAi.initialize`.

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';

import 'registry_evidence_web.dart'
    show markDownloadedThisRun, unmarkDownloadedThisRun;

/// The Cache API cache core keeps downloads in (`WebCacheService.cacheName`).
const _cacheName = 'flutter_gemma_models';

final _cleared = <String>{};

/// Removes every copy of [variant]'s files from this page, once per page:
/// its install records (`uninstallEmbedder` when the active embedder reads a
/// file, else `uninstallModel`), OPFS files of their install names and Cache
/// API entries of their URLs. Throws [StateError] when a copy is left.
///
/// A later call for the same variant leaves the page as it is (its copies
/// came from this run's download) and unmarks the variant, so the mark
/// stands only when [confirmFreshWebInstall] finds every file again after
/// the install that follows. [uninstall] replaces the install-record step
/// in tests.
Future<void> clearForFreshWebInstall(
  CatalogVariant variant, {
  Future<void> Function(CatalogVariant variant)? uninstall,
}) async {
  if (_cleared.contains(variant.id)) {
    unmarkDownloadedThisRun(variant);
    return;
  }
  await (uninstall ?? _uninstall)(variant);
  await _eval(_script(variant, remove: true));
  final left = await _storedCopies(variant);
  if (left.isNotEmpty) {
    throw StateError(
      '${variant.id}: still stored after clearing: ${left.join(', ')}',
    );
  }
  _cleared.add(variant.id);
}

/// Removes [variant]'s install records through the public API.
Future<void> _uninstall(CatalogVariant variant) async {
  for (final file in variant.files) {
    final name = file.installFilename;
    final embedderReads =
        FlutterEdgeAi.activeEmbedderSpec?.files.any(
          (f) => f.filename == name,
        ) ??
        false;
    if (embedderReads) {
      await FlutterEdgeAi.uninstallEmbedder();
    } else if (await FlutterEdgeAi.isModelInstalled(name)) {
      await FlutterEdgeAi.uninstallModel(name);
    }
  }
}

/// After [variant]'s catalog install: when [clearForFreshWebInstall] emptied
/// the page first and every file is stored again, this run downloaded them,
/// and the variant is marked so its checks record. Otherwise nothing is
/// marked and its checks print FEA_EVIDENCE_SKIP.
Future<void> confirmFreshWebInstall(CatalogVariant variant) async {
  if (!_cleared.contains(variant.id)) return;
  final stored = (await _storedFiles(variant)).toSet();
  if (variant.files.every((f) => stored.contains(f.installFilename))) {
    markDownloadedThisRun(variant);
  }
}

/// The copies of [variant]'s files on the page, each named by where it is.
Future<List<String>> _storedCopies(CatalogVariant variant) async => [
  for (final hit in await _hits(variant)) '${hit[0]} ${hit[1]}',
];

/// The install names of [variant]'s files that have a copy on the page.
Future<List<String>> _storedFiles(CatalogVariant variant) async => [
  for (final hit in await _hits(variant)) hit[2],
];

/// `[where, what, install name]` for each copy found.
Future<List<List<String>>> _hits(CatalogVariant variant) async {
  final found = await _eval(_script(variant, remove: false));
  return [
    for (final hit in (found as List?) ?? const [])
      [for (final part in hit as List) part as String],
  ];
}

String _script(CatalogVariant variant, {required bool remove}) {
  final files = [
    for (final f in variant.files) {'name': f.installFilename, 'url': f.url},
  ];
  return '''(async () => {
    const files = ${jsonEncode(files)};
    const remove = $remove;
    const hits = [];
    const opfs = await navigator.storage.getDirectory();
    for (const f of files) {
      try {
        await opfs.getFileHandle(f.name);
        hits.push(['opfs', f.name, f.name]);
        if (remove) await opfs.removeEntry(f.name);
      } catch (e) { if (e && e.name !== 'NotFoundError' && e.name !== 'TypeMismatchError') throw e; }
    }
    // A key whose path does not decode (a stray '%' in another app's entry)
    // is compared undecoded: it can still equal ours, never fail the clear.
    const decoded = (path) => { try { return decodeURIComponent(path); } catch (e) { return path; } };
    if (await caches.has('$_cacheName')) {
      const cache = await caches.open('$_cacheName');
      for (const req of await cache.keys()) {
        const k = new URL(req.url);
        for (const f of files) {
          const u = new URL(f.url);
          if (k.origin === u.origin && decoded(k.pathname) === decoded(u.pathname)) {
            hits.push(['cache', req.url, f.name]);
            if (remove) await cache.delete(req);
          }
        }
      }
    }
    return hits;
  })()''';
}

Future<Object?> _eval(String js) async =>
    (await globalContext
            .callMethod<JSPromise<JSAny?>>('eval'.toJS, js.toJS)
            .toDart)
        ?.dartify();
