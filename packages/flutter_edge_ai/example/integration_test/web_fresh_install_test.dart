// The web fresh-install helper (web_fresh_install.dart): what it removes
// from the page, what it leaves, and when a variant counts as downloaded by
// this run. Model-free (the install records are a stub, the page's OPFS and
// Cache API hold placeholder bytes). A browser test under test/ cannot import
// integration_test/, so this runs under flutter drive (Rule 6; no setUp,
// Rule 6b); each test adds its name to the response data under
// `web_fresh_install_ran`, so an empty run shows:
//   flutter drive --driver=test_driver/integration_test.dart \
//     --target=integration_test/web_fresh_install_test.dart -d web-server

import 'dart:js_interop';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtEmbedders, LiteRtLmModels;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:web/web.dart' as web;

import 'registry_evidence_web.dart' show isDownloadedThisRun;
import 'web_fresh_install.dart';

/// The Cache API cache core downloads into (`WebCacheService.cacheName`).
const _cacheName = 'flutter_gemma_models';

/// A key another app could leave in the same cache: its path is not valid
/// percent-encoding, so `decodeURIComponent` throws on it.
const _malformedKey = 'https://huggingface.co/other/resolve/main/%E0%A4%A';

Future<web.Cache> _cache() => web.window.caches.open(_cacheName).toDart;

Future<void> _store(CatalogVariant variant) async {
  final root = await web.window.navigator.storage.getDirectory().toDart;
  final cache = await _cache();
  for (final f in variant.files) {
    await root
        .getFileHandle(
          f.installFilename,
          web.FileSystemGetFileOptions(create: true),
        )
        .toDart;
    await cache.put(f.url.toJS, web.Response('bytes'.toJS)).toDart;
  }
}

Future<bool> _inOpfs(String name) async {
  final root = await web.window.navigator.storage.getDirectory().toDart;
  try {
    await root.getFileHandle(name).toDart;
    return true;
  } catch (_) {
    return false;
  }
}

Future<bool> _inCache(String url) async =>
    (await (await _cache()).match(url.toJS).toDart) != null;

/// Records that the test named [name] ran to its end.
void _ran(String name) {
  final data = IntegrationTestWidgetsFlutterBinding.instance.reportData ??=
      <String, dynamic>{};
  ((data['web_fresh_install_ran'] ??= <String>[]) as List).add(name);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'removes every copy, leaves an undecodable unrelated key, and marks '
    'the variant only after its files are stored again',
    (_) async {
      final variant = LiteRtEmbedders.embeddinggemma2Text270m.generic;
      final file = variant.files.single;
      await _store(variant);
      await (await _cache())
          .put(_malformedKey.toJS, web.Response('x'.toJS))
          .toDart;
      var uninstalls = 0;
      Future<void> uninstall(CatalogVariant _) async => uninstalls++;

      await clearForFreshWebInstall(variant, uninstall: uninstall);

      expect(uninstalls, 1);
      expect(await _inOpfs(file.installFilename), isFalse);
      expect(await _inCache(file.url), isFalse);
      expect(await _inCache(_malformedKey), isTrue);
      expect(isDownloadedThisRun(variant), isFalse);

      // Nothing stored again: the install did not download.
      await confirmFreshWebInstall(variant);
      expect(isDownloadedThisRun(variant), isFalse);

      // The install stored the files again.
      await _store(variant);
      await confirmFreshWebInstall(variant);
      expect(isDownloadedThisRun(variant), isTrue);

      // A second clear on this page keeps this run's copies but takes the mark
      // off until the next install is confirmed.
      await clearForFreshWebInstall(variant, uninstall: uninstall);
      expect(uninstalls, 1);
      expect(await _inOpfs(file.installFilename), isTrue);
      expect(isDownloadedThisRun(variant), isFalse);
      await confirmFreshWebInstall(variant);
      expect(isDownloadedThisRun(variant), isTrue);
      _ran('clear and confirm');
    },
  );

  testWidgets('an install that was not cleared first is never marked', (
    _,
  ) async {
    final variant = LiteRtLmModels.gemma4E2bIt.webGpu;
    await _store(variant);
    await confirmFreshWebInstall(variant);
    expect(isDownloadedThisRun(variant), isFalse);
    _ran('confirm without clear');
  });
}
