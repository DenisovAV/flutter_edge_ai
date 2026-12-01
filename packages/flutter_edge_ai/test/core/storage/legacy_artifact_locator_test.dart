// Where an adopted file of the four old roles is (design 4.2, B124): the
// artifact keys the locator writes, each one the manifest grammar accepts.
// A web `fromFile` (review item 22) cannot reach the locator: FileSource
// refuses construction on the web, so no web record has a file source.
//
// Run: flutter test test/core/storage/legacy_artifact_locator_test.dart

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/legacy_artifact_locator.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

const _id = 'inference:0123456789abcdef';

void main() {
  String native(ModelSource source, {bool copies = false}) =>
      LegacyArtifactLocator.native(
        bundledResourcesAreCopies: () => copies,
      ).locate(installationId: _id, path: 'm.task', source: source);

  String web(WebStorageMode mode, ModelSource source) =>
      LegacyArtifactLocator.web(
        mode,
      ).locate(installationId: _id, path: 'm.task', source: source);

  test('native: core\'s file, the app\'s file, a bundle resource', () {
    expect(native(NetworkSource('https://h/m.task')), 'legacy:m.task');
    expect(native(FileSource('/data/app/m.task')), 'app:/data/app/m.task');
    expect(isAbsoluteAppPath(r'\\server\share\m.task'), isTrue);
    expect(isAbsoluteAppPath(r'\\?\C:\m.task'), isTrue);
    expect(isAbsoluteAppPath(r'C:\m.task'), isTrue);
    expect(isAbsoluteAppPath('m.task'), isFalse);
    expect(native(BundledSource('m.task')), 'bundle:m.task');
    expect(native(BundledSource('m.task'), copies: true), 'legacy:m.task');
  });

  test('web: the Cache API key is the normalized URL, percent-encoded '
      '(B124), and decodes back to it', () {
    const url = 'https://h/a%2Fb%25c/m.task?download=true';
    final key = web(WebStorageMode.cacheApi, NetworkSource(url));
    expect(key, startsWith('cache:flutter_gemma_models|'));
    expect(key.substring(key.indexOf('|') + 1), isNot(contains('/')));
    expect(
      Uri.decodeComponent(key.substring(key.indexOf('|') + 1)),
      'https://h/a%2Fb%25c/m.task',
    );
  });

  test('web: streaming is the OPFS root file; none mode its hex directory', () {
    expect(
      web(WebStorageMode.streaming, NetworkSource('https://h/m.task')),
      'opfs:m.task',
    );
    expect(
      web(WebStorageMode.none, NetworkSource('https://h/m.task')),
      'none:0123456789abcdef/m.task',
    );
  });

  test('every key it writes is one the manifest grammar reads', () {
    for (final key in [
      native(NetworkSource('https://h/m.task')),
      native(FileSource('/data/app/m.task')),
      native(BundledSource('m.task')),
      web(WebStorageMode.cacheApi, NetworkSource('https://h/a%2Fb/m.task')),
      web(WebStorageMode.cacheApi, AssetSource('models/m.task')),
      web(WebStorageMode.cacheApi, BundledSource('m.task')),
      web(WebStorageMode.streaming, NetworkSource('https://h/m.task')),
      web(WebStorageMode.none, NetworkSource('https://h/m.task')),
    ]) {
      expect(isArtifactKey(key), isTrue, reason: key);
    }
  });
}
