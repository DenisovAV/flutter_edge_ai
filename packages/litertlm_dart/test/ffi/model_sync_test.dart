@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/model_sync_ffi.dart'
    show modelSyncStatusCodeForError;
import 'package:test/test.dart';

final class _RecordingWriter implements RangeWriter {
  final BytesBuilder _builder = BytesBuilder(copy: false);
  bool closed = false;

  @override
  void write(Uint8List data) {
    if (closed) throw StateError('writer closed');
    _builder.add(data);
  }

  Uint8List takeBytes() => _builder.takeBytes();
}

void main() {
  test('SyncOptions validates threshold range', () {
    expect(SyncOptions().fullDownloadThreshold, isNull);
    expect(SyncOptions(fullDownloadThreshold: 0.0).fullDownloadThreshold, 0.0);
    expect(SyncOptions(fullDownloadThreshold: 1.0).fullDownloadThreshold, 1.0);
    expect(
      () => SyncOptions(fullDownloadThreshold: -0.01),
      throwsArgumentError,
    );
    expect(() => SyncOptions(fullDownloadThreshold: 1.01), throwsArgumentError);
    expect(
      () => SyncOptions(fullDownloadThreshold: double.nan),
      throwsArgumentError,
    );
  });

  test('ModelSync.update and cacheSync reject empty paths/ids', () async {
    Future<void> noop(int o, int l, RangeWriter w) async {}
    await expectLater(ModelSync.update(null, '', noop), throwsArgumentError);
    await expectLater(ModelSync.cacheSync('', 'id', noop), throwsArgumentError);
    await expectLater(
      ModelSync.cacheSync('/tmp', '', noop),
      throwsArgumentError,
    );
  });

  test(
    'fileRangeFetcher slices accurately and guards offset > length',
    () async {
      final tmp = Directory.systemTemp.createTempSync('ms_file_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final file = File('${tmp.path}/data.bin')
        ..writeAsBytesSync([for (var i = 0; i < 100; i++) i]);
      final fetcher = ModelSync.fileRangeFetcher(file.path);

      final w = _RecordingWriter();
      await fetcher(10, 5, w);
      expect(w.takeBytes(), [10, 11, 12, 13, 14]);

      final tail = _RecordingWriter();
      await fetcher(97, 20, tail);
      expect(tail.takeBytes(), [97, 98, 99]);

      await expectLater(fetcher(101, 4, _RecordingWriter()), throwsRangeError);
      await expectLater(
        ModelSync.fileRangeFetcher('${tmp.path}/missing.bin')(
          0,
          4,
          _RecordingWriter(),
        ),
        throwsA(isA<PathNotFoundException>()),
      );
    },
  );

  test('httpRangeFetcher handles 206, truncated 206, 200 fallback, 404/416, '
      'and cross-origin redirect header stripping', () async {
    final payload = Uint8List.fromList([for (var i = 0; i < 64; i++) i]);
    final receivedHeaders = <String, HttpHeaders>{};

    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(other.close);
    other.listen((req) async {
      receivedHeaders[req.uri.path] = req.headers;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 2-5/64');
      req.response.add(payload.sublist(2, 6));
      await req.response.close();
    });

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      receivedHeaders[req.uri.path] = req.headers;
      switch (req.uri.path) {
        case '/ok206':
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 10-19/64',
          );
          req.response.add(payload.sublist(10, 20));
          await req.response.close();
        case '/truncated206':
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-9/64',
          );
          req.response.add(payload.sublist(0, 5));
          await req.response.close();
        case '/ok200':
          req.response.statusCode = HttpStatus.ok;
          req.response.add(payload);
          await req.response.close();
        case '/redirect-cross':
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${other.port}/target',
          );
          await req.response.close();
        case '/redirect-same':
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(HttpHeaders.locationHeader, '/ok206');
          await req.response.close();
        case '/redirect-file':
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'file:///etc/passwd',
          );
          await req.response.close();
        case '/missing':
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        case '/range-err':
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await req.response.close();
      }
    });

    Uri url(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

    final w206 = _RecordingWriter();
    await ModelSync.httpRangeFetcher(url('/ok206'))(10, 10, w206);
    expect(w206.takeBytes(), payload.sublist(10, 20));

    await expectLater(
      ModelSync.httpRangeFetcher(url('/truncated206'))(
        0,
        10,
        _RecordingWriter(),
      ),
      throwsA(isA<HttpException>()),
    );

    final w200 = _RecordingWriter();
    await ModelSync.httpRangeFetcher(url('/ok200'))(5, 8, w200);
    expect(w200.takeBytes(), payload.sublist(5, 13));

    await expectLater(
      ModelSync.httpRangeFetcher(url('/ok200'))(100, 4, _RecordingWriter()),
      throwsA(
        isA<HttpRangeStatusException>().having(
          (e) => e.statusCode,
          'statusCode',
          HttpStatus.requestedRangeNotSatisfiable,
        ),
      ),
    );

    final wCross = _RecordingWriter();
    await ModelSync.httpRangeFetcher(
      url('/redirect-cross'),
      headers: {
        'Authorization': 'Bearer secret',
        'Proxy-Authorization': 'Basic secret',
        'Cookie': 'sid=1',
      },
    )(2, 4, wCross);
    expect(wCross.takeBytes(), payload.sublist(2, 6));
    expect(receivedHeaders['/target']?.value('authorization'), isNull);
    expect(receivedHeaders['/target']?.value('proxy-authorization'), isNull);
    expect(receivedHeaders['/target']?.value('cookie'), isNull);

    final wSame = _RecordingWriter();
    await ModelSync.httpRangeFetcher(
      url('/redirect-same'),
      headers: {'Authorization': 'Bearer keep'},
    )(10, 10, wSame);
    expect(receivedHeaders['/ok206']?.value('authorization'), 'Bearer keep');

    await expectLater(
      ModelSync.httpRangeFetcher(url('/redirect-file'))(
        0,
        4,
        _RecordingWriter(),
      ),
      throwsFormatException,
    );

    for (final (path, expected) in [('/missing', 404), ('/range-err', 416)]) {
      await expectLater(
        ModelSync.httpRangeFetcher(url(path))(0, 4, _RecordingWriter()),
        throwsA(
          isA<HttpRangeStatusException>().having(
            (e) => e.statusCode,
            'statusCode',
            expected,
          ),
        ),
      );
    }
  });

  test(
    'modelSyncStatusCodeForError preserves UNAVAILABLE and DEADLINE_EXCEEDED',
    () {
      expect(modelSyncStatusCodeForError(TimeoutException('t')), 4);
      expect(modelSyncStatusCodeForError(const SocketException('offline')), 14);
      expect(modelSyncStatusCodeForError(const HttpException('bad')), 14);
      final uri = Uri.parse('https://example.com/m');
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(404, uri)),
        5,
      );
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(416, uri)),
        11,
      );
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(401, uri)),
        16,
      );
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(403, uri)),
        7,
      );
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(408, uri)),
        4,
      );
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(429, uri)),
        8,
      );
      expect(
        modelSyncStatusCodeForError(HttpRangeStatusException(503, uri)),
        14,
      );
      expect(modelSyncStatusCodeForError(ArgumentError('bad')), 3);
      expect(modelSyncStatusCodeForError(const FormatException('bad')), 3);
      expect(modelSyncStatusCodeForError(RangeError('bad')), 11);
      expect(
        modelSyncStatusCodeForError(
          const PathNotFoundException('x', OSError()),
        ),
        5,
      );
    },
  );

  test(
    'check_embedding_exports.py MODEL_SYNC_SYMBOLS matches model_sync_ffi.dart',
    () {
      final src = File('lib/src/ffi/model_sync_ffi.dart').readAsStringSync();
      final called = {
        for (final m in RegExp(
          r'\b(litert_lm_model_sync_[a-z_]+)\b',
        ).allMatches(src))
          m.group(1)!,
      };
      final gate = File(
        'native/litert_lm/check_embedding_exports.py',
      ).readAsStringSync();
      final listed = RegExp(
        r'MODEL_SYNC_SYMBOLS = \[(.*?)\]',
        dotAll: true,
      ).firstMatch(gate)!.group(1)!;
      final expected = {
        for (final m in RegExp(
          r'"(litert_lm_model_sync_[a-z_]+)"',
        ).allMatches(listed))
          m.group(1)!,
      };
      expect(called, expected);
    },
  );

  test(
    'ModelSync.httpRangeFetcher validates url, timeout, overflow, headerless '
    '206, and clamped mid-file 206',
    () async {
      expect(
        () => ModelSync.httpRangeFetcher(Uri.parse('file:///etc/passwd')),
        throwsArgumentError,
      );
      expect(
        () => ModelSync.httpRangeFetcher(
          Uri.parse('https://example.com/m'),
          timeout: Duration.zero,
        ),
        throwsArgumentError,
      );
      await expectLater(
        ModelSync.httpRangeFetcher(Uri.parse('https://example.com/m'))(
          0x7ffffffffffffff0,
          32,
          _RecordingWriter(),
        ),
        throwsRangeError,
      );

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) async {
        switch (req.uri.path) {
          case '/no-cr-short':
            req.response.statusCode = HttpStatus.partialContent;
            req.response.add([1, 2, 3]);
            await req.response.close();
          case '/no-cr-short-stated':
            req.response.statusCode = HttpStatus.partialContent;
            req.response.contentLength = 3;
            req.response.add([1, 2, 3]);
            await req.response.close();
          case '/clamped':
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 0-3/100',
            );
            req.response.add([1, 2, 3, 4]);
            await req.response.close();
          case '/clamped-unknown-total':
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 0-3/*',
            );
            req.response.add([1, 2, 3, 4]);
            await req.response.close();
          case '/tail':
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 6-9/10',
            );
            req.response.add([7, 8, 9, 10]);
            await req.response.close();
          case '/chunked-200':
            // No Content-Length: `HttpServer` sends it chunked.
            req.response.add([1, 2, 3, 4]);
            await req.response.close();
          case '/short-200':
            final socket = await req.response.detachSocket(writeHeaders: false);
            socket.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: 20\r\n'
              'Connection: close\r\n\r\n'
              '1234',
            );
            await socket.flush();
            await socket.close();
          case '/truncated-200-before-offset':
            final socket = await req.response.detachSocket(writeHeaders: false);
            socket.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: 20\r\n'
              'Connection: close\r\n\r\n'
              '1',
            );
            await socket.flush();
            await socket.close();
          case '/stalled-404':
            final socket = await req.response.detachSocket(writeHeaders: false);
            socket.write(
              'HTTP/1.1 404 Not Found\r\n'
              'Content-Length: 1024\r\n'
              'Connection: close\r\n\r\n'
              '1',
            );
            await socket.flush();
            await Future<void>.delayed(const Duration(milliseconds: 400));
            await socket.close();
        }
      });
      Uri url(String p) => Uri.parse('http://127.0.0.1:${server.port}$p');

      await expectLater(
        ModelSync.httpRangeFetcher(url('/no-cr-short'))(
          0,
          10,
          _RecordingWriter(),
        ),
        throwsA(isA<HttpException>()),
      );
      // A short length alone does not say the file ends there.
      await expectLater(
        ModelSync.httpRangeFetcher(url('/no-cr-short-stated'))(
          0,
          10,
          _RecordingWriter(),
        ),
        throwsA(isA<HttpException>()),
      );
      await expectLater(
        ModelSync.httpRangeFetcher(url('/clamped'))(0, 10, _RecordingWriter()),
        throwsA(
          isA<HttpRangeStatusException>().having(
            (e) => e.statusCode,
            'statusCode',
            HttpStatus.partialContent,
          ),
        ),
      );
      // Nothing says the file ends at byte 3, so the short range is not taken.
      await expectLater(
        ModelSync.httpRangeFetcher(url('/clamped-unknown-total'))(
          0,
          10,
          _RecordingWriter(),
        ),
        throwsA(
          isA<HttpRangeStatusException>().having(
            (e) => e.statusCode,
            'statusCode',
            HttpStatus.partialContent,
          ),
        ),
      );
      await expectLater(
        ModelSync.httpRangeFetcher(url('/chunked-200'))(
          0,
          10,
          _RecordingWriter(),
        ),
        throwsA(isA<HttpException>()),
      );
      // The file's stated end: shorter than asked, and complete.
      final tail = _RecordingWriter();
      await ModelSync.httpRangeFetcher(url('/tail'))(6, 10, tail);
      expect(tail.takeBytes(), [7, 8, 9, 10]);
      await expectLater(
        ModelSync.httpRangeFetcher(url('/short-200'))(
          2,
          10,
          _RecordingWriter(),
        ),
        throwsA(isA<HttpException>()),
      );
      await expectLater(
        ModelSync.httpRangeFetcher(url('/truncated-200-before-offset'))(
          5,
          4,
          _RecordingWriter(),
        ),
        throwsA(isA<HttpException>()),
      );
      await expectLater(
        ModelSync.httpRangeFetcher(
          url('/stalled-404'),
          timeout: const Duration(milliseconds: 100),
        )(0, 4, _RecordingWriter()),
        throwsA(
          isA<HttpRangeStatusException>().having(
            (e) => e.statusCode,
            'statusCode',
            HttpStatus.notFound,
          ),
        ),
      );
    },
  );

  test(
    'ModelSync native error throws exported LiteRtLmNativeException',
    () async {
      await expectLater(
        ModelSync.planFromFile(null, (
          int offset,
          int length,
          RangeWriter writer,
        ) async {
          writer.write(Uint8List.fromList([1, 2, 3, 4]));
        }),
        throwsA(isA<LiteRtLmNativeException>()),
      );
    },
  );

  test(
    'ModelSync.planFromFile crosses worker isolate and surfaces fetcher error',
    () async {
      final uri = Uri.parse('https://example.com/missing.litertlm');
      await expectLater(
        ModelSync.planFromFile(null, (
          int offset,
          int length,
          RangeWriter writer,
        ) async {
          throw HttpRangeStatusException(HttpStatus.notFound, uri);
        }),
        throwsA(
          isA<HttpRangeStatusException>()
              .having((e) => e.statusCode, 'statusCode', HttpStatus.notFound)
              .having((e) => e.uri, 'uri', uri),
        ),
      );
    },
  );
}
