@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/model_sync_ffi.dart'
    show checkModelSyncPath, modelSyncStatusCodeForError;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

final class _RecordingWriter implements RangeWriter {
  final BytesBuilder _builder = BytesBuilder();

  @override
  void write(Uint8List data) => _builder.add(data);

  Uint8List get bytes => _builder.toBytes();
}

/// A `.litertlm` whose sections hold 20,000 bytes of each of [fills], with
/// their sha256 in the header unless [hashes] is false.
Uint8List _bundle(List<int> fills, {bool hashes = true}) {
  final sections = [for (final fill in fills) List.filled(20000, fill)];
  return litertlmContainer(
    [
      for (final bytes in sections)
        (type: sectionTfliteWeights, modelType: 'w', bytes: bytes),
    ],
    items: {
      if (hashes)
        for (final (i, bytes) in sections.indexed)
          i: {'sha256': '${sha256.convert(bytes)}'},
    },
  );
}

/// Serves with [handle] until the test ends; returns the server's base URL.
Future<Uri> _serve(Future<void> Function(HttpRequest) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((req) async {
    try {
      await handle(req);
      await req.response.close();
    } on Exception {
      // The client closed the connection.
    }
  });
  return Uri.parse('http://127.0.0.1:${server.port}');
}

/// Answers [req] with the range of [file] it asks for, recorded in [ranges].
void _answerRange(HttpRequest req, Uint8List file, [List<String>? ranges]) {
  final range = req.headers.value('range')!;
  ranges?.add(range);
  final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
  final start = int.parse(match[1]!);
  final last = int.parse(match[2]!);
  final end = last < file.length ? last + 1 : file.length;
  req.response
    ..statusCode = HttpStatus.partialContent
    ..headers.set('content-range', 'bytes $start-${end - 1}/${file.length}')
    ..add(Uint8List.sublistView(file, start, end));
}

TypeMatcher<HttpRangeStatusException> _statusException(int code) =>
    isA<HttpRangeStatusException>().having(
      (e) => e.statusCode,
      'statusCode',
      code,
    );

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('model_sync_'));
  tearDown(() => dir.deleteSync(recursive: true));

  String write(String name, List<int> bytes) =>
      (File('${dir.path}/$name')..writeAsBytesSync(bytes)).path;

  test('SyncOptions validates the threshold', () {
    expect(SyncOptions().fullDownloadThreshold, isNull);
    expect(SyncOptions(fullDownloadThreshold: 0.0).fullDownloadThreshold, 0.0);
    expect(SyncOptions(fullDownloadThreshold: 1.0).fullDownloadThreshold, 1.0);
    for (final bad in [-0.01, 1.01, double.nan]) {
      expect(
        () => SyncOptions(fullDownloadThreshold: bad),
        throwsArgumentError,
      );
    }
  });

  test('empty paths and ids are refused', () async {
    Future<void> noop(int o, int l, RangeWriter w) async {}
    await expectLater(
      ModelSync.updateModel(null, '', noop),
      throwsArgumentError,
    );
    await expectLater(ModelSync.cacheSync('', 'id', noop), throwsArgumentError);
    await expectLater(
      ModelSync.cacheSync('/tmp', '', noop),
      throwsArgumentError,
    );
  });

  test('a path outside ASCII is refused where native paths are ANSI', () {
    void check(String? path, {required bool ansi}) =>
        checkModelSyncPath(path, 'path', ansiPaths: ansi);
    expect(() => check(r'C:\Users\Žofie\m', ansi: true), throwsArgumentError);
    expect(() => check(r'C:\Users\Zofie\m', ansi: true), returnsNormally);
    expect(() => check(null, ansi: true), returnsNormally);
    expect(() => check(r'C:\Users\Žofie\m', ansi: false), returnsNormally);
  });

  group('createFileRangeFetcher', () {
    test('reads the range, up to the end of the file', () async {
      final path = write('data.bin', [for (var i = 0; i < 100; i++) i]);
      final fetch = ModelSync.createFileRangeFetcher(path);
      final middle = _RecordingWriter();
      await fetch(10, 5, middle);
      expect(middle.bytes, [10, 11, 12, 13, 14]);
      final tail = _RecordingWriter();
      await fetch(97, 20, tail);
      expect(tail.bytes, [97, 98, 99]);
    });

    test(
      'a missing file is an error',
      () => expectLater(
        ModelSync.createFileRangeFetcher('${dir.path}/none')(
          0,
          4,
          _RecordingWriter(),
        ),
        throwsA(isA<PathNotFoundException>()),
      ),
    );
  });

  group('createHttpRangeFetcher', () {
    final payload = Uint8List.fromList([for (var i = 0; i < 64; i++) i]);

    Future<Uint8List> fetch(
      Uri url,
      int offset,
      int length, {
      Map<String, String>? headers,
      Duration timeout = const Duration(seconds: 30),
    }) async {
      final writer = _RecordingWriter();
      await ModelSync.createHttpRangeFetcher(
        url,
        headers: headers,
        timeout: timeout,
      )(offset, length, writer);
      return writer.bytes;
    }

    test('refuses a URL that is not http(s) and a timeout of 0', () {
      expect(
        () => ModelSync.createHttpRangeFetcher(Uri.parse('file:///etc/passwd')),
        throwsArgumentError,
      );
      expect(
        () => ModelSync.createHttpRangeFetcher(
          Uri.parse('https://example.com/m'),
          timeout: Duration.zero,
        ),
        throwsArgumentError,
      );
    });

    test('asks for the bytes as they are, whatever the caller set', () async {
      late HttpHeaders seen;
      final url = await _serve((req) async {
        seen = req.headers;
        _answerRange(req, payload);
      });
      expect(
        await fetch(
          url,
          10,
          10,
          headers: {'X-Own': '1', 'accept-encoding': 'gzip', 'range': 'x'},
        ),
        payload.sublist(10, 20),
      );
      expect(seen['accept-encoding'], ['identity']);
      expect(seen['range'], ['bytes=10-19']);
      expect(seen.value('x-own'), '1');
    });

    test('a 200 serves the head of the file and refuses an offset', () async {
      final url = await _serve((req) async => req.response.add(payload));
      expect(await fetch(url, 0, 8), payload.sublist(0, 8));
      expect(await fetch(url, 0, 100), payload);
      await expectLater(fetch(url, 5, 8), throwsUnsupportedError);
    });

    test('a 206 must hold exactly the range it states', () async {
      final url = await _serve((req) async {
        final [range, size] = req.uri.pathSegments;
        req.response.statusCode = HttpStatus.partialContent;
        if (range != 'none') {
          req.response.headers.set('content-range', 'bytes $range/*');
        }
        req.response.add(payload.sublist(0, int.parse(size)));
      });
      Future<Uint8List> get(String path) => fetch(url.resolve(path), 6, 10);

      expect(await get('/6-15/10'), hasLength(10));
      expect(await get('/6-9/4'), hasLength(4), reason: 'the file ends there');
      expect(await get('/none/10'), hasLength(10));
      for (final path in ['/6-15/9', '/none/3']) {
        await expectLater(get(path), throwsA(isA<HttpException>()));
      }
      for (final path in ['/6-9/5', '/5-14/10', '/6-16/11', '/x/10']) {
        await expectLater(get(path), throwsA(_statusException(206)));
      }
    });

    test('an error status is thrown without reading its body', () async {
      final url = await _serve((req) async {
        req.response
          ..statusCode = int.parse(req.uri.pathSegments.single)
          ..contentLength = 1024
          ..add([1]);
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 400));
      });
      for (final code in [404, 416]) {
        await expectLater(
          fetch(
            url.resolve('/$code'),
            0,
            4,
            timeout: const Duration(milliseconds: 300),
          ),
          throwsA(_statusException(code)),
        );
      }
    });

    test('a body that stalls ends at the timeout', () async {
      final url = await _serve((req) async {
        req.response
          ..contentLength = payload.length
          ..add(payload.sublist(0, 4));
        await req.response.flush();
        await Future<void>.delayed(const Duration(seconds: 2));
      });
      await expectLater(
        fetch(url, 0, 64, timeout: const Duration(milliseconds: 300)),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('credentials stay on their origin through redirects', () async {
      final seen = <String, HttpHeaders>{};
      Future<void> answer(HttpRequest req) async {
        seen['${req.uri.port}${req.uri.path}'] = req.headers;
        _answerRange(req, payload);
      }

      final other = await _serve(answer);
      late final Uri url;
      url = await _serve((req) async {
        final to = switch (req.uri.path) {
          '/cross' => '$other/target',
          '/same' => '/target',
          '/file' => 'file:///etc/passwd',
          '/loop' => '/loop',
          _ => null,
        };
        if (req.uri.path == '/no-location' || to != null) {
          req.response.statusCode = HttpStatus.found;
          if (to != null) req.response.headers.set('location', to);
        } else {
          seen['own'] = req.headers;
          _answerRange(req, payload);
        }
      });
      const secrets = {
        'Authorization': 'Bearer secret',
        'Proxy-Authorization': 'Basic secret',
        'Cookie': 'sid=1',
      };
      Future<Uint8List> get(String path) =>
          fetch(url.resolve(path), 2, 4, headers: secrets);

      // Twice with one fetcher: the first redirect must not take the
      // credentials from its next request.
      final origin = <String?>[];
      final crossing = await _serve((req) async {
        origin.add(req.headers.value('authorization'));
        req.response
          ..statusCode = HttpStatus.found
          ..headers.set('location', '$other/target');
      });
      final fetcher = ModelSync.createHttpRangeFetcher(
        crossing,
        headers: secrets,
      );
      for (var i = 0; i < 2; i++) {
        final writer = _RecordingWriter();
        await fetcher(2, 4, writer);
        expect(writer.bytes, payload.sublist(2, 6));
        final crossed = seen.remove(seen.keys.single)!;
        for (final name in secrets.keys) {
          expect(crossed.value(name), isNull, reason: name);
        }
      }
      expect(origin, ['Bearer secret', 'Bearer secret']);

      expect(await get('/cross'), payload.sublist(2, 6));
      seen.clear();
      expect(await get('/same'), payload.sublist(2, 6));
      expect(seen['own']!.value('authorization'), 'Bearer secret');
      for (final path in ['/file', '/loop', '/no-location']) {
        await expectLater(get(path), throwsA(_statusException(302)));
      }
    });

    test('a redirect from https to http is refused', () async {
      final plain = await _serve((req) async => _answerRange(req, payload));
      await HttpOverrides.runZoned(
        () => expectLater(
          fetch(Uri.parse('https://example.com/m?token=SECRET'), 0, 4),
          throwsA(
            _statusException(302).having(
              (e) => '$e',
              'text',
              allOf(contains('refused'), isNot(contains('SECRET'))),
            ),
          ),
        ),
        createHttpClient: (_) => _RedirectingClient('$plain/m?token=SECRET'),
      );
    });

    test('no error text holds a secret of the URL or the headers', () async {
      final url = await _serve((req) async {
        switch (req.uri.path) {
          case '/404':
            req.response.statusCode = HttpStatus.notFound;
          case '/ignored':
            req.response.add(payload);
          case '/loop':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set('location', '${req.uri}');
          case '/cut': // dart:io's own HttpException
            final socket = await req.response.detachSocket(writeHeaders: false);
            socket.write(
              'HTTP/1.1 206 Partial Content\r\nContent-Length: 9\r\n\r\n1',
            );
            await socket.close();
        }
      });
      for (final path in ['/404', '/ignored', '/loop', '/cut']) {
        final secret = url.replace(
          path: path,
          userInfo: 'user:SECRET',
          query: 'token=SECRET',
          fragment: 'SECRET',
        );
        await expectLater(
          fetch(secret, 1, 9),
          throwsA(
            predicate(
              (Object e) => '$e'.contains(path) && !'$e'.contains('SECRET'),
            ),
          ),
          reason: path,
        );
      }
      await expectLater(
        fetch(url, 0, 4, headers: {'Authorization': 'SECRET\n'}),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e',
            'text',
            allOf(contains('Authorization'), isNot(contains('SECRET'))),
          ),
        ),
      );
    });
  });

  test('the status native gets for each fetcher error', () {
    HttpRangeStatusException http(int code) =>
        HttpRangeStatusException(code, '');
    final expected = <Object, int>{
      TimeoutException('t'): 4,
      http(408): 4,
      http(416): 11,
      UnsupportedError('no ranges'): 12,
      const SocketException('offline'): 14,
      const HttpException('cut'): 14,
      http(500): 14,
      http(599): 14,
      const LiteRtLmNativeException('write failed'): 15,
      const HandshakeException('bad certificate'): 2,
      http(401): 2,
      http(404): 2,
      http(429): 2,
      const PathNotFoundException('x', OSError()): 2,
      RangeError('a bug'): 2,
    };
    for (final MapEntry(:key, :value) in expected.entries) {
      expect(modelSyncStatusCodeForError(key), value, reason: '$key');
    }
  });

  test('HttpRangeStatusException is a LiteRtLmException', () {
    expect(const HttpRangeStatusException(404, 'x'), isA<LiteRtLmException>());
  });

  group('natively', () {
    final older = _bundle([1, 2, 3]);
    final newer = _bundle([1, 2, 4]);

    test('only the changed section is downloaded', () async {
      final ranges = <String>[];
      final url = await _serve((req) async => _answerRange(req, newer, ranges));
      final fetch = ModelSync.createHttpRangeFetcher(url);
      final local = write('m.litertlm', older);

      final plan = await ModelSync.planSync(local, fetch);
      expect(plan.isUpToDate, isFalse);
      expect(plan.bytesToReuse, 40000);
      expect(plan.bytesToDownload, inExclusiveRange(20000, 21000));
      expect(plan.totalRemoteSize, inInclusiveRange(60000, newer.length));
      expect(plan.format(), contains('DIFFERENTIAL'));
      expect(ranges, ['bytes=0-16383']);

      ranges.clear();
      await ModelSync.updateModel(local, local, fetch);
      expect(File(local).readAsBytesSync(), newer);
      expect(ranges, hasLength(2));
      expect((await ModelSync.planSync(local, fetch)).isUpToDate, isTrue);
    });

    test('a fetcher may write a whole section in one call', () async {
      final bytes = [
        for (var i = 0; i < 600000; i++) (i * 31 + i ~/ 256) & 255,
      ];
      final remote = litertlmContainer([
        (type: sectionTfliteWeights, modelType: 'w', bytes: bytes),
      ]);
      final local = write('m.litertlm', older);
      var largest = 0;
      await ModelSync.updateModel(local, local, (offset, length, writer) async {
        final data = Uint8List.sublistView(
          remote,
          offset,
          min(offset + length, remote.length),
        );
        largest = max(largest, data.length);
        writer.write(data);
      });
      expect(File(local).readAsBytesSync(), remote);
      expect(largest, greaterThan(2 * 256 * 1024));
    });

    test('without sha256 values the whole file is downloaded', () async {
      final path = write('remote', _bundle([1, 2, 4], hashes: false));
      final plan = await ModelSync.planSync(
        write('m.litertlm', _bundle([1, 2, 3], hashes: false)),
        ModelSync.createFileRangeFetcher(path),
      );
      expect(plan.bytesToReuse, 0);
      expect(plan.bytesToDownload, plan.totalRemoteSize);
    });

    test('the threshold reaches LiteRT-LM', () async {
      final plan = await ModelSync.planSync(
        write('m.litertlm', older),
        ModelSync.createFileRangeFetcher(write('remote', newer)),
        options: SyncOptions(fullDownloadThreshold: 0.1),
      );
      expect(plan.bytesToReuse, 0);
    });

    test('a server without ranges is read once, in full', () async {
      var whole = 0;
      final url = await _serve((req) async {
        if (req.headers.value('range')!.startsWith('bytes=0-')) whole++;
        req.response.add(newer);
      });
      final local = write('m.litertlm', older);
      final printed = <String>[];
      await runZoned(
        () => ModelSync.updateModel(
          local,
          local,
          ModelSync.createHttpRangeFetcher(url),
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(File(local).readAsBytesSync(), newer);
      expect(whole, 2, reason: 'the header probe and the download');
      expect(printed, isEmpty, reason: 'nothing failed');
    });

    test('a truncated source without sha256 values fails', () async {
      final remote = _bundle([1, 2], hashes: false);
      final path = write('remote', remote.sublist(0, 30000));
      final out = '${dir.path}/out.litertlm';
      await expectLater(
        ModelSync.updateModel(
          null,
          out,
          ModelSync.createFileRangeFetcher(path),
        ),
        throwsA(isA<LiteRtLmNativeException>()),
      );
      expect(File(out).existsSync(), isFalse);
    });

    test('cacheSync keeps its file offline, and says so', () async {
      final cached = await ModelSync.cacheSync(
        dir.path,
        'org/model',
        ModelSync.createFileRangeFetcher(write('remote', older)),
      );
      expect(cached, startsWith(dir.path));
      expect(File(cached).readAsBytesSync(), older);

      final printed = <String>[];
      final again = await runZoned(
        () => ModelSync.cacheSync(
          dir.path,
          'org/model',
          (_, _, _) async => throw const SocketException('offline'),
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(again, cached);
      expect(printed.single, allOf(contains('offline'), contains(cached)));
    });

    test('cacheSync does not hide a failed TLS handshake', () async {
      await ModelSync.cacheSync(
        dir.path,
        'm',
        ModelSync.createFileRangeFetcher(write('remote', older)),
      );
      // Plain HTTP where https is asked for.
      final url = await _serve((req) async => _answerRange(req, newer));
      await expectLater(
        ModelSync.cacheSync(
          dir.path,
          'm',
          ModelSync.createHttpRangeFetcher(url.replace(scheme: 'https')),
        ),
        throwsA(isA<HandshakeException>()),
      );
    });

    test("the fetcher's own error is thrown", () async {
      await expectLater(
        ModelSync.planSync(
          null,
          (_, _, _) async => throw const HttpRangeStatusException(404, 'gone'),
        ),
        throwsA(_statusException(404)),
      );
    });

    test('a refused file is a LiteRtLmNativeException', () async {
      late RangeWriter late;
      await expectLater(
        ModelSync.planSync(null, (_, _, writer) async {
          late = writer;
          writer.write(Uint8List.fromList([1, 2, 3, 4]));
        }),
        throwsA(isA<LiteRtLmNativeException>()),
      );
      expect(() => late.write(Uint8List(1)), throwsStateError);
    });
  });

  test(
    'check_embedding_exports.py MODEL_SYNC_SYMBOLS matches model_sync_ffi.dart',
    () {
      Set<String> symbols(String text) => {
        for (final m in RegExp(
          r'\blitert_lm_model_sync_[a-z_]+\b',
        ).allMatches(text))
          m[0]!,
      };
      final gate = File(
        'native/litert_lm/check_embedding_exports.py',
      ).readAsStringSync();
      final listed = RegExp(
        r'MODEL_SYNC_SYMBOLS = \[(.*?)\]',
        dotAll: true,
      ).firstMatch(gate)![1]!;
      final called = RegExp(r'\b_?b\.litert_lm_model_sync_[a-z_]+\b');
      final source = File('lib/src/ffi/model_sync_ffi.dart').readAsStringSync();
      expect(
        symbols([for (final m in called.allMatches(source)) m[0]!].join(' ')),
        symbols(listed),
      );
    },
  );
}

/// An [HttpClient] whose every response is a redirect to [location]: a TLS
/// server would need a certificate the client trusts.
final class _RedirectingClient implements HttpClient {
  _RedirectingClient(this.location);

  final String location;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _RedirectingRequest(this);

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}

final class _RedirectingRequest implements HttpClientRequest {
  _RedirectingRequest(this.client);

  final _RedirectingClient client;

  @override
  HttpHeaders get headers => _LocationHeader(client.location);

  @override
  Future<HttpClientResponse> close() async => _RedirectingResponse(headers);

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}

final class _RedirectingResponse implements HttpClientResponse {
  _RedirectingResponse(this.headers);

  @override
  final HttpHeaders headers;

  @override
  int get statusCode => HttpStatus.found;

  @override
  bool get isRedirect => true;

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}

final class _LocationHeader implements HttpHeaders {
  _LocationHeader(this.location);

  final String location;

  @override
  String? value(String name) => name == 'location' ? location : null;

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}
