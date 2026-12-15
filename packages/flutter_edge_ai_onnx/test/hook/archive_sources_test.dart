import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_edge_ai_onnx/src/hook/archive_sources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;
  late File dest;
  final good = utf8.encode('the pinned archive');
  final goodSha = sha256.convert(good).toString();
  final official = Uri.parse('https://github.com/microsoft/onnxruntime/a.tgz');
  final mirror = Uri.parse(
    'https://github.com/DenisovAV/flutter_edge_ai/a.tgz',
  );

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('archive_sources_test');
    dest = File('${tmp.path}/a.tgz');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// A fetcher serving [bodies] by URL; a URL that is absent answers 404.
  ArchiveFetch serving(Map<Uri, List<int>> bodies, List<Uri> asked) =>
      (url, file, log) async {
        asked.add(url);
        final body = bodies[url];
        if (body == null) {
          log('download failed (HTTP 404) for $url');
          return false;
        }
        file.writeAsBytesSync(body);
        return true;
      };

  test('an unavailable official URL falls through to the mirror', () async {
    final asked = <Uri>[];
    final result = await fetchPinnedArchive(
      sources: [official, mirror],
      sha256Hex: goodSha,
      dest: dest,
      fetch: serving({mirror: good}, asked),
      log: (_) {},
    );
    expect(result.ok, isTrue);
    expect(result.source, mirror);
    expect(asked, [official, mirror]);
    expect(dest.readAsBytesSync(), good);
  });

  test('the first source that serves the pinned bytes wins', () async {
    final asked = <Uri>[];
    final result = await fetchPinnedArchive(
      sources: [official, mirror],
      sha256Hex: goodSha,
      dest: dest,
      fetch: serving({official: good, mirror: good}, asked),
      log: (_) {},
    );
    expect(result.source, official);
    expect(asked, [official]);
  });

  test('different bytes are an error, and no later source is tried', () async {
    final asked = <Uri>[];
    final result = await fetchPinnedArchive(
      sources: [official, mirror],
      sha256Hex: goodSha,
      dest: dest,
      fetch: serving({official: utf8.encode('tampered'), mirror: good}, asked),
      log: (_) {},
    );
    expect(result.ok, isFalse);
    expect(result.error, contains('CHECKSUM MISMATCH'));
    expect(result.error, contains('$official'));
    expect(asked, [official]);
    expect(dest.existsSync(), isFalse);
  });

  test('no source serving the file names every source tried', () async {
    final result = await fetchPinnedArchive(
      sources: [official, mirror],
      sha256Hex: goodSha,
      dest: dest,
      fetch: serving({}, []),
      log: (_) {},
    );
    expect(result.ok, isFalse);
    expect(result.error, contains('$official'));
    expect(result.error, contains('$mirror'));
    expect(dest.existsSync(), isFalse);
  });

  test('an empty source list is an error', () async {
    final result = await fetchPinnedArchive(
      sources: const [],
      sha256Hex: goodSha,
      dest: dest,
      fetch: serving({}, []),
      log: (_) {},
    );
    expect(result.ok, isFalse);
  });

  group('httpArchiveFetch', () {
    late HttpServer server;
    late Uri base;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = Uri.parse('http://127.0.0.1:${server.port}');
      server.listen((request) async {
        switch (request.uri.path) {
          case '/a.tgz':
            request.response.add(good);
          case '/cut.tgz':
            final socket = await request.response.detachSocket(
              writeHeaders: false,
            );
            socket.add(
              utf8.encode(
                'HTTP/1.1 200 OK\r\n'
                'Content-Length: ${good.length * 10}\r\n\r\n',
              ),
            );
            socket.add(good);
            await socket.flush();
            socket.destroy();
            return;
          case '/moved.tgz':
            request.response
              ..statusCode = HttpStatus.found
              ..headers.set(HttpHeaders.locationHeader, '/a.tgz');
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    test('200 writes the body', () async {
      expect(
        await httpArchiveFetch(base.resolve('/a.tgz'), dest, (_) {}),
        isTrue,
      );
      expect(dest.readAsBytesSync(), good);
    });

    test('a redirect is followed', () async {
      expect(
        await httpArchiveFetch(base.resolve('/moved.tgz'), dest, (_) {}),
        isTrue,
      );
      expect(dest.readAsBytesSync(), good);
    });

    test('404 is an unavailable source, and no file is left', () async {
      final log = <String>[];
      expect(
        await httpArchiveFetch(base.resolve('/gone.tgz'), dest, log.add),
        isFalse,
      );
      expect(dest.existsSync(), isFalse);
      expect(log.single, contains('HTTP 404'));
    });

    test('a body cut short is an unavailable source, no file left', () async {
      final log = <String>[];
      expect(
        await fetchWithRetry(
          base.resolve('/cut.tgz'),
          dest,
          log.add,
          sleep: (_) async {},
        ),
        isFalse,
      );
      expect(dest.existsSync(), isFalse);
      expect(log.last, contains('interrupted'));
      expect(log.last, contains('after 4 attempts'));
    });

    test('a refused connection is an unavailable source', () async {
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      expect(
        await fetchWithRetry(
          Uri.parse('http://127.0.0.1:$port/a.tgz'),
          dest,
          (_) {},
          sleep: (_) async {},
        ),
        isFalse,
      );
    });

    test('a local write failure is thrown, not blamed on the source', () async {
      final unwritable = File('${tmp.path}/missing/dir/a.tgz');
      await expectLater(
        httpArchiveFetch(base.resolve('/a.tgz'), unwritable, (_) {}),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  test(
    'every Microsoft archive in the hook is mirrored under its own name',
    () {
      // The hook lists Microsoft's release URL and, right after it, the same
      // file on this repository's mirror release; a URL list that names
      // Microsoft without the mirror would break with the next 404.
      final hook = File('hook/build.dart').readAsStringSync();
      final joined = hook.replaceAll(RegExp(r"'\s*\n\s*'"), '');
      final official = RegExp(
        r"https://github\.com/microsoft/(onnxruntime(?:-genai)?)/releases/"
        r"download/v([0-9.]+)/([^']+)'",
      ).allMatches(joined).toList();
      expect(official, isNotEmpty);
      for (final m in official) {
        final mirror =
            'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
            'mirror-${m[1]}-v${m[2]}/${m[3]}';
        final next = joined.substring(m.end, m.end + mirror.length + 40);
        expect(next, contains(mirror), reason: 'no mirror after ${m[3]}');
      }
    },
  );

  group('fetchWithRetry', () {
    final url = Uri.parse('https://repo1.maven.org/a.aar');

    /// Attempts answering [results] in turn; counts the calls.
    ({FetchAttempt attempt, List<int> calls}) scripted(
      List<AttemptResult> results,
    ) {
      final calls = <int>[];
      return (
        calls: calls,
        attempt: (u, file) async {
          final r = results[calls.length];
          calls.add(1);
          if (r.isOk) file.writeAsBytesSync(good);
          return r;
        },
      );
    }

    test(
      '429, 429, 200 succeeds on the third attempt, waits 2 s then 4 s',
      () async {
        final s = scripted([
          const AttemptResult.status(429),
          const AttemptResult.status(429),
          const AttemptResult.ok(),
        ]);
        final waits = <Duration>[];
        final log = <String>[];
        final ok = await fetchWithRetry(
          url,
          dest,
          log.add,
          attempt: s.attempt,
          sleep: (d) async => waits.add(d),
          jitter: () => 0,
        );
        expect(ok, isTrue);
        expect(s.calls, hasLength(3));
        expect(waits, [const Duration(seconds: 2), const Duration(seconds: 4)]);
        expect(log, hasLength(2));
        expect(log.first, contains('HTTP 429'));
        expect(log.first, contains('attempt 1 of 4'));
        expect(log.first, contains('2.0 s'));
        expect(dest.readAsBytesSync(), good);
      },
    );

    test('jitter adds up to half of the wait', () async {
      final waits = <Duration>[];
      await fetchWithRetry(
        url,
        dest,
        (_) {},
        attempt: scripted([
          const AttemptResult.status(503),
          const AttemptResult.ok(),
        ]).attempt,
        sleep: (d) async => waits.add(d),
        jitter: () => 1,
      );
      expect(waits.single, const Duration(seconds: 3));
    });

    test('Retry-After is honoured', () async {
      final waits = <Duration>[];
      await fetchWithRetry(
        url,
        dest,
        (_) {},
        attempt: scripted([
          const AttemptResult.status(429, retryAfter: Duration(seconds: 7)),
          const AttemptResult.ok(),
        ]).attempt,
        sleep: (d) async => waits.add(d),
        jitter: () => 0,
      );
      expect(waits, [const Duration(seconds: 7)]);
    });

    test('a Retry-After above 60 s ends this source, no retry', () async {
      final s = scripted([
        const AttemptResult.status(429, retryAfter: Duration(seconds: 7)),
        const AttemptResult.status(429, retryAfter: Duration(seconds: 3600)),
        const AttemptResult.ok(),
      ]);
      final waits = <Duration>[];
      final log = <String>[];
      final ok = await fetchWithRetry(
        url,
        dest,
        log.add,
        attempt: s.attempt,
        sleep: (d) async => waits.add(d),
        jitter: () => 0,
      );
      expect(ok, isFalse);
      expect(s.calls, hasLength(2));
      expect(waits, [const Duration(seconds: 7)]);
      expect(log.last, contains('asked for a wait of 3600 s (Retry-After)'));
    });

    test('Retry-After 0 waits the backoff, a short one the backoff', () async {
      final waits = <Duration>[];
      final ok = await fetchWithRetry(
        url,
        dest,
        (_) {},
        attempt: scripted([
          const AttemptResult.status(503, retryAfter: Duration.zero),
          const AttemptResult.status(503, retryAfter: Duration(seconds: 1)),
          const AttemptResult.ok(),
        ]).attempt,
        sleep: (d) async => waits.add(d),
        jitter: () => 0,
      );
      expect(ok, isTrue);
      expect(waits, [const Duration(seconds: 2), const Duration(seconds: 4)]);
    });

    test('a 404 is not retried', () async {
      final s = scripted([const AttemptResult.status(404)]);
      final waits = <Duration>[];
      final ok = await fetchWithRetry(
        url,
        dest,
        (_) {},
        attempt: s.attempt,
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isFalse);
      expect(s.calls, hasLength(1));
      expect(waits, isEmpty);
    });

    for (final status in [400, 403, 404, 410]) {
      test('HTTP $status is not retried', () async {
        final s = scripted([AttemptResult.status(status)]);
        expect(
          await fetchWithRetry(
            url,
            dest,
            (_) {},
            attempt: s.attempt,
            sleep: (_) async {},
          ),
          isFalse,
        );
        expect(s.calls, hasLength(1));
      });
    }

    for (final status in [500, 502, 503, 504]) {
      test('HTTP $status is retried', () async {
        final s = scripted([
          AttemptResult.status(status),
          const AttemptResult.ok(),
        ]);
        expect(
          await fetchWithRetry(
            url,
            dest,
            (_) {},
            attempt: s.attempt,
            sleep: (_) async {},
          ),
          isTrue,
        );
        expect(s.calls, hasLength(2));
      });
    }

    test('a certificate failure is not retried', () async {
      final s = scripted([const AttemptResult.permanentError('bad cert')]);
      expect(
        await fetchWithRetry(
          url,
          dest,
          (_) {},
          attempt: s.attempt,
          sleep: (_) async {},
        ),
        isFalse,
      );
      expect(s.calls, hasLength(1));
    });

    test('jitter at 0.5 adds a quarter of the wait', () async {
      final waits = <Duration>[];
      await fetchWithRetry(
        url,
        dest,
        (_) {},
        attempt: scripted([
          const AttemptResult.status(503),
          const AttemptResult.ok(),
        ]).attempt,
        sleep: (d) async => waits.add(d),
        jitter: () => 0.5,
      );
      expect(waits.single, const Duration(milliseconds: 2500));
    });

    test('waits past the total budget end the retries', () async {
      final s = scripted(
        List.filled(
          4,
          const AttemptResult.status(429, retryAfter: Duration(seconds: 50)),
        ),
      );
      final waits = <Duration>[];
      final log = <String>[];
      final ok = await fetchWithRetry(
        url,
        dest,
        log.add,
        attempt: s.attempt,
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isFalse);
      expect(waits, hasLength(2)); // 50 + 50 s; a third would pass 120 s
      expect(s.calls, hasLength(3));
      expect(log.last, contains("50 s (the server's Retry-After)"));
      expect(log.last, contains('budget'));
    });

    test('a network error and a 503 are retried', () async {
      final s = scripted([
        const AttemptResult.networkError('connection reset'),
        const AttemptResult.status(503),
        const AttemptResult.ok(),
      ]);
      expect(
        await fetchWithRetry(
          url,
          dest,
          (_) {},
          attempt: s.attempt,
          sleep: (_) async {},
        ),
        isTrue,
      );
      expect(s.calls, hasLength(3));
    });

    test(
      'attempts exhausted: 4 tries, false, so the caller reports it',
      () async {
        final s = scripted(List.filled(4, const AttemptResult.status(429)));
        final log = <String>[];
        final ok = await fetchWithRetry(
          url,
          dest,
          log.add,
          attempt: s.attempt,
          sleep: (_) async {},
        );
        expect(ok, isFalse);
        expect(s.calls, hasLength(4));
        expect(log.last, contains('after 4 attempts'));
        expect(dest.existsSync(), isFalse);
      },
    );

    test(
      'exhausted attempts end in the same error as an unavailable source',
      () async {
        final result = await fetchPinnedArchive(
          sources: [url],
          sha256Hex: goodSha,
          dest: dest,
          fetch: (u, f, log) => fetchWithRetry(
            u,
            f,
            log,
            attempt: scripted(
              List.filled(4, const AttemptResult.status(429)),
            ).attempt,
            sleep: (_) async {},
          ),
          log: (_) {},
        );
        expect(result.ok, isFalse);
        expect(result.error, contains('not available from any source'));
        expect(result.error, contains('$url'));
      },
    );

    test('a checksum mismatch is not retried', () async {
      final s = scripted([const AttemptResult.ok(), const AttemptResult.ok()]);
      final result = await fetchPinnedArchive(
        sources: [url],
        sha256Hex: sha256.convert(utf8.encode('other')).toString(),
        dest: dest,
        fetch: (u, f, log) =>
            fetchWithRetry(u, f, log, attempt: s.attempt, sleep: (_) async {}),
        log: (_) {},
      );
      expect(result.error, contains('CHECKSUM MISMATCH'));
      expect(s.calls, hasLength(1));
    });

    test('parseRetryAfter reads seconds and HTTP dates', () {
      final now = DateTime.utc(2026, 12, 14, 12);
      expect(parseRetryAfter('5', now), const Duration(seconds: 5));
      expect(
        parseRetryAfter('Mon, 14 Dec 2026 12:00:30 GMT', now),
        const Duration(seconds: 30),
      );
      expect(
        parseRetryAfter('Mon, 14 Dec 2026 11:00:00 GMT', now),
        Duration.zero,
      );
      expect(parseRetryAfter('soon', now), isNull);
      expect(parseRetryAfter(null, now), isNull);
    });

    test('parseRetryAfter clamps a huge value to a day, never negative', () {
      final now = DateTime.utc(2026, 12, 14, 12);
      // Duration(seconds: 10000000000000) wraps to a negative duration.
      expect(parseRetryAfter('10000000000000', now), const Duration(days: 1));
      expect(parseRetryAfter('-5', now), Duration.zero);
      expect(
        parseRetryAfter('Fri, 14 Dec 2096 12:00:00 GMT', now),
        const Duration(days: 1),
      );
    });

    test('the real client reads Retry-After from a 429', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var hits = 0;
      server.listen((request) async {
        hits++;
        if (hits < 3) {
          request.response
            ..statusCode = 429
            ..headers.set(HttpHeaders.retryAfterHeader, '9');
        } else {
          request.response.add(good);
        }
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final waits = <Duration>[];
      final ok = await fetchWithRetry(
        Uri.parse('http://127.0.0.1:${server.port}/a.tgz'),
        dest,
        (_) {},
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isTrue);
      expect(hits, 3);
      expect(waits, [const Duration(seconds: 9), const Duration(seconds: 9)]);
      expect(dest.readAsBytesSync(), good);
    });
  });
  group('the real client', () {
    final sockets = <Socket>[];
    final servers = <ServerSocket>[];
    tearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      sockets.clear();
      for (final server in servers) {
        await server.close();
      }
      servers.clear();
    });

    /// A loopback server that hands each connection to [onConnect]; returns
    /// its port.
    Future<int> raw(void Function(Socket) onConnect) async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      servers.add(server);
      server.listen((socket) {
        sockets.add(socket);
        socket.listen((_) {}, onError: (_) {}, cancelOnError: true);
        socket.done.catchError((_) {});
        onConnect(socket);
      });
      return server.port;
    }

    /// Writes [head] as the response and then holds the connection open.
    Future<int> answering(String head, [List<int> body = const []]) =>
        raw((socket) {
          socket.add(utf8.encode(head));
          socket.add(body);
        });

    test(
      'a repeated Retry-After is read as none: the backoff, retried',
      () async {
        var hits = 0;
        final port = await raw((socket) {
          hits++;
          socket.add(
            utf8.encode(
              hits == 1
                  ? 'HTTP/1.1 429 Too Many Requests\r\n'
                        'Retry-After: 9\r\nRetry-After: 30\r\n'
                        'Content-Length: 0\r\nConnection: close\r\n\r\n'
                  : 'HTTP/1.1 200 OK\r\nContent-Length: ${good.length}\r\n'
                        'Connection: close\r\n\r\n',
            ),
          );
          if (hits > 1) socket.add(good);
          socket.close();
        });
        final waits = <Duration>[];
        final ok = await fetchWithRetry(
          Uri.parse('http://127.0.0.1:$port/a.tgz'),
          dest,
          (_) {},
          sleep: (d) async => waits.add(d),
          jitter: () => 0,
        );
        expect(ok, isTrue);
        expect(waits, [const Duration(seconds: 2)]);
        expect(dest.readAsBytesSync(), good);
      },
    );

    test('a 14-digit Retry-After ends this source at once', () async {
      final port = await answering(
        'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 10000000000000\r\n'
        'Content-Length: 0\r\n\r\n',
      );
      final waits = <Duration>[];
      final log = <String>[];
      final ok = await fetchWithRetry(
        Uri.parse('http://127.0.0.1:$port/a.tgz'),
        dest,
        log.add,
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isFalse);
      expect(waits, isEmpty);
      expect(log.last, contains('asked for a wait of 86400 s'));
    });

    test(
      'a 200 body that stalls times out, is retried, and leaves no file',
      () async {
        final port = await answering(
          'HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n',
          good,
        );
        final waits = <Duration>[];
        final log = <String>[];
        final ok = await fetchWithRetry(
          Uri.parse('http://127.0.0.1:$port/a.tgz'),
          dest,
          log.add,
          attempt: httpAttempt(idle: const Duration(milliseconds: 100)),
          maxAttempts: 2,
          sleep: (d) async => waits.add(d),
        );
        expect(ok, isFalse);
        expect(waits, hasLength(1));
        expect(log.last, contains('interrupted'));
        expect(log.last, contains('TimeoutException'));
        expect(dest.existsSync(), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a server that never answers times out and is retried', () async {
      final port = await raw((_) {});
      final waits = <Duration>[];
      final log = <String>[];
      final ok = await fetchWithRetry(
        Uri.parse('http://127.0.0.1:$port/a.tgz'),
        dest,
        log.add,
        attempt: httpAttempt(connect: const Duration(milliseconds: 100)),
        maxAttempts: 2,
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isFalse);
      expect(waits, hasLength(1));
      expect(log.last, contains('TimeoutException'));
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'an error status whose body stalls still ends with its status',
      () async {
        final port = await answering(
          'HTTP/1.1 404 Not Found\r\nContent-Length: 1000\r\n\r\n',
        );
        final log = <String>[];
        final ok = await fetchWithRetry(
          Uri.parse('http://127.0.0.1:$port/a.tgz'),
          dest,
          log.add,
          attempt: httpAttempt(idle: const Duration(milliseconds: 100)),
          sleep: (_) async {},
        );
        expect(ok, isFalse);
        expect(log.single, contains('HTTP 404'));
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test('a refused connection is retried', () async {
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      final waits = <Duration>[];
      expect(
        await fetchWithRetry(
          Uri.parse('http://127.0.0.1:$port/a.tgz'),
          dest,
          (_) {},
          sleep: (d) async => waits.add(d),
        ),
        isFalse,
      );
      expect(waits, hasLength(3));
    });

    test('a redirect loop is not retried', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(HttpHeaders.locationHeader, '/loop');
        await request.response.close();
      });
      final waits = <Duration>[];
      final log = <String>[];
      final ok = await fetchWithRetry(
        Uri.parse('http://127.0.0.1:${server.port}/loop'),
        dest,
        log.add,
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isFalse);
      expect(waits, isEmpty);
      expect(log.single, contains('Redirect loop'));
    });

    test('a server that does not speak TLS is not retried', () async {
      // What a captive portal does: a plain HTTP answer to the TLS hello.
      final port = await answering(
        'HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n',
      );
      final waits = <Duration>[];
      final log = <String>[];
      final ok = await fetchWithRetry(
        Uri.parse('https://127.0.0.1:$port/a.tgz'),
        dest,
        log.add,
        sleep: (d) async => waits.add(d),
      );
      expect(ok, isFalse);
      expect(waits, isEmpty);
      expect(log.single, contains('HandshakeException'));
    });
  });

  test('a partial download that cannot be deleted is logged', () async {
    final locked = Directory('${tmp.path}/locked')..createSync();
    final stale = File('${locked.path}/a.tgz')..writeAsBytesSync(good);
    await Process.run('chmod', ['555', locked.path]);
    addTearDown(() => Process.run('chmod', ['755', locked.path]));
    final log = <String>[];
    await fetchPinnedArchive(
      sources: [official],
      sha256Hex: goodSha,
      dest: stale,
      fetch: serving({}, []),
      log: log.add,
    );
    expect(log.first, contains('could not delete the partial download'));
  }, skip: Platform.isWindows ? 'chmod' : false);
}
