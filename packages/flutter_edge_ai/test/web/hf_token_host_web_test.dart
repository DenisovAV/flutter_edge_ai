// The web install attaches the Hugging Face token passed to initialize only
// to a URL whose host is huggingface.co or one of its subdomains, as native
// does (test/core/tts_byte_progress_test.dart); a host that only contains
// the name gets none.
//
// tool/test_all.sh runs it under dart2js and dart2wasm; by hand:
//   flutter test --platform chrome test/web/hf_token_host_web_test.dart
@TestOn('browser')
library;

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/handlers/web_network_source_handler.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late _Downloads downloads;
  late WebNetworkSourceHandler handler;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    downloads = _Downloads();
    final repository = InMemoryModelRepository();
    await ServiceRegistry.initialize(
      downloadService: downloads,
      modelRepository: repository,
      webStorageMode: WebStorageMode.none,
      huggingFaceToken: 'hf_registry',
    );
    handler = WebNetworkSourceHandler(
      downloadService: downloads,
      repository: repository,
      cacheService: _UnusedCache(),
      huggingFaceToken: 'hf_registry',
    );
  });

  tearDown(ServiceRegistry.reset);

  Future<String?> tokenSentTo(String url, {String? token}) async {
    await handler.install(NetworkSource(url, authToken: token));
    return downloads.tokens.single;
  }

  test('huggingface.co and its subdomains get the token', () async {
    expect(
      await tokenSentTo('https://huggingface.co/org/repo/resolve/main/m.bin'),
      'hf_registry',
    );
    downloads.tokens.clear();
    expect(
      await tokenSentTo('https://cdn-lfs.huggingface.co/repos/ab/cd/m.bin'),
      'hf_registry',
    );
  });

  test('a host that only contains huggingface.co gets none', () async {
    for (final url in [
      'https://huggingface.co.example.com/org/repo/m.bin',
      'https://myhuggingface.co/org/repo/m.bin',
      'https://nothuggingface.co/org/repo/m.bin',
      'https://huggingface.com/org/repo/m.bin',
      'https://example.com/huggingface.co/m.bin',
    ]) {
      downloads.tokens.clear();
      expect(await tokenSentTo(url), isNull, reason: url);
    }
  });

  test('a Hugging Face URL that is not https gets none', () async {
    for (final url in [
      'http://huggingface.co/org/repo/resolve/main/m.bin',
      'http://cdn-lfs.huggingface.co/repos/ab/cd/m.bin',
    ]) {
      downloads.tokens.clear();
      expect(await tokenSentTo(url), isNull, reason: url);
    }
  });

  test("the source's own token is sent to any host", () async {
    expect(await tokenSentTo('https://example.com/m.bin', token: 'own'), 'own');
  });
}

/// Records the token of each download and stores nothing.
final class _Downloads implements WebDownloadService {
  final tokens = <String?>[];

  @override
  final WebCacheService cacheService = _UnusedCache();

  @override
  WebStorageMode get webStorageMode => WebStorageMode.none;

  @override
  String locationOf(String url, String targetPath) => 'none';

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    tokens.add(token);
    yield 100;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _UnusedCache implements WebCacheService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
