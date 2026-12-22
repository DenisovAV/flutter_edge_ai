import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:showcase_functions/src/stores.dart';
import 'package:showcase_functions/src/submission.dart';
import 'package:test/test.dart';

/// A [StoreCheck] whose every request gets [status] and [body]; the URLs it
/// asked for go to [requests].
StoreCheck _stores(int status, [Object? body, List<Uri>? requests]) => StoreCheck(
  MockClient((request) async {
    requests?.add(request.url);
    return http.Response(body is String ? body : jsonEncode(body), status);
  }),
);

Matcher _refused(String message) =>
    throwsA(isA<SubmissionException>().having((e) => e.message, 'message', contains(message)));

Matcher _unavailable(Service service) =>
    throwsA(isA<StoreUnavailableException>().having((e) => e.service, 'service', service));

void main() {
  group('Microsoft Store', () {
    test('an app the store lists', () async {
      final requests = <Uri>[];
      await _stores(200, '<html>', requests).microsoftStore('9WZDNCRFJ3TJ');
      expect(requests.single.host, 'apps.microsoft.com');
      expect(requests.single.path, '/detail/9WZDNCRFJ3TJ');
    });

    test('404 and 410 (its "not found" page) refuse the submission', () async {
      for (final status in [404, 410]) {
        await expectLater(_stores(status, '').microsoftStore('9ZZZZZZZZZZZ'), _refused('Microsoft Store has no app'));
      }
    });

    test('any other answer is the store being unavailable', () async {
      await expectLater(_stores(503, '').microsoftStore('9WZDNCRFJ3TJ'), _unavailable(Service.microsoftStore));
    });
  });

  group('GitHub Releases', () {
    test('sums download_count over every asset of every release', () async {
      final requests = <Uri>[];
      final downloads = await _stores(200, [
        {
          'tag_name': 'v2',
          'assets': [
            {'name': 'app.dmg', 'download_count': 10},
            {'name': 'app.exe', 'download_count': 5},
          ],
        },
        {'tag_name': 'v1', 'assets': <Object?>[]},
        {
          'tag_name': 'v0',
          'assets': [
            {'name': 'app.AppImage', 'download_count': 1},
          ],
        },
      ], requests).gitHubReleases('bixat', 'bixAI-Releases');
      expect(downloads, 16);
      expect(requests.single.host, 'api.github.com');
      expect(requests.single.path, '/repos/bixat/bixAI-Releases/releases');
    });

    test('refuses a repository that does not exist or has no release', () async {
      await expectLater(_stores(404, '{}').gitHubReleases('a', 'b'), _refused('no public repository a/b'));
      await expectLater(_stores(200, <Object?>[]).gitHubReleases('a', 'b'), _refused('a/b has no releases'));
    });

    test('another 403 is GitHub being unavailable, not a refusal', () async {
      await expectLater(_stores(403, '{}').gitHubReleases('a', 'b'), _unavailable(Service.gitHubReleases));
    });
  });

  group('GitHub Releases paging and limits', () {
    test('follows rel="next" on the API host, 100 releases a page, and adds every page', () async {
      final requests = <Uri>[];
      final stores = StoreCheck(
        MockClient((request) async {
          requests.add(request.url);
          final page = int.parse(request.url.queryParameters['page'] ?? '1');
          return http.Response(
            jsonEncode([
              {
                'assets': [
                  {'download_count': page},
                ],
              },
            ]),
            200,
            headers: {
              if (page < 3)
                'link':
                    '<https://api.github.com/repos/o/r/releases?per_page=100&page=${page + 1}>; rel="next", '
                    '<https://api.github.com/repos/o/r/releases?per_page=100&page=3>; rel="last"',
            },
          );
        }),
      );
      expect(await stores.gitHubReleases('o', 'r'), 1 + 2 + 3);
      expect(requests, hasLength(3));
      expect(requests.every((uri) => uri.queryParameters['per_page'] == '100'), isTrue);
    });

    test('stops after ${StoreCheck.maxReleasePages} pages', () async {
      var requests = 0;
      final stores = StoreCheck(
        MockClient((request) async {
          requests++;
          return http.Response(
            jsonEncode([
              {
                'assets': [
                  {'download_count': 1},
                ],
              },
            ]),
            200,
            headers: {'link': '<https://api.github.com/repos/o/r/releases?page=${requests + 1}>; rel="next"'},
          );
        }),
      );
      expect(await stores.gitHubReleases('o', 'r'), StoreCheck.maxReleasePages);
      expect(requests, StoreCheck.maxReleasePages);
    });

    test('a next page on another host is not followed', () async {
      final requests = <Uri>[];
      final stores = StoreCheck(
        MockClient((request) async {
          requests.add(request.url);
          return http.Response(
            jsonEncode([
              {
                'assets': [
                  {'download_count': 4},
                ],
              },
            ]),
            200,
            headers: {'link': '<https://evil.example.com/x>; rel="next"'},
          );
        }),
      );
      expect(await stores.gitHubReleases('o', 'r'), 4);
      expect(requests.single.host, 'api.github.com');
    });

    test('a spent rate limit leaves the downloads unchecked instead of failing the submission', () async {
      for (final headers in [
        {'x-ratelimit-remaining': '0'},
        {'retry-after': '60'},
      ]) {
        final stores = StoreCheck(MockClient((_) async => http.Response('{}', 403, headers: headers)));
        expect(await stores.gitHubReleases('o', 'r'), isNull, reason: '$headers');
      }
      expect(await _stores(429, '{}').gitHubReleases('o', 'r'), isNull);
    });

    test('an answer that is not a list is GitHub being unavailable, not "no releases"', () async {
      await expectLater(_stores(200, {'message': 'x'}).gitHubReleases('o', 'r'), _unavailable(Service.gitHubReleases));
      await expectLater(_stores(200, '<html>').gitHubReleases('o', 'r'), _unavailable(Service.gitHubReleases));
    });

    test('the refusals name the download page field', () async {
      await expectLater(_stores(404, '{}').gitHubReleases('a', 'b'), _refused('Download page: GitHub has no'));
      await expectLater(_stores(200, <Object?>[]).gitHubReleases('a', 'b'), _refused('Download page: a/b has no'));
    });
  });

  group('bounded answers', () {
    StoreCheck streaming(int bytes, {bool withLength = true}) => StoreCheck(
      MockClient.streaming((request, _) async {
        final chunk = List.filled(64 * 1024, 0x20);
        Stream<List<int>> body() async* {
          for (var sent = 0; sent < bytes; sent += chunk.length) {
            yield chunk;
          }
        }

        return http.StreamedResponse(body(), 200, contentLength: withLength ? bytes : null);
      }),
    );

    Matcher tooLarge(Service service) => throwsA(
      isA<StoreUnavailableException>()
          .having((e) => e.service, 'service', service)
          .having((e) => e.detail, 'detail', contains('more than ${8 * 1024 * 1024} bytes')),
    );

    test('an API answer over 8 MB is the service being unavailable', () async {
      for (final withLength in [true, false]) {
        await expectLater(
          streaming(9 * 1024 * 1024, withLength: withLength).gitHubReleases('o', 'r'),
          tooLarge(Service.gitHubReleases),
          reason: 'content-length: $withLength',
        );
        await expectLater(
          streaming(9 * 1024 * 1024, withLength: withLength).appStore(1),
          tooLarge(Service.appStore),
          reason: 'content-length: $withLength',
        );
      }
    });
  });

  test('a chunk past the limit is refused before it is kept', () async {
    // Reading any byte of this chunk fails: only a check before the copy
    // refuses it as too large.
    final stores = StoreCheck(
      MockClient.streaming((_, _) async => http.StreamedResponse(Stream.value(_Unreadable(9 * 1024 * 1024)), 200)),
    );
    await expectLater(
      stores.gitHubReleases('o', 'r'),
      throwsA(isA<StoreUnavailableException>().having((e) => e.detail, 'detail', contains('more than'))),
    );
  });

  test('a declared length over the limit is refused before the body is read', () async {
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    final stores = StoreCheck(
      MockClient.streaming((_, _) async => http.StreamedResponse(body.stream, 200, contentLength: 9 * 1024 * 1024)),
    );
    // The body never ends: only the declared length can refuse it in time.
    await expectLater(
      stores.gitHubReleases('o', 'r').timeout(const Duration(seconds: 2)),
      throwsA(isA<StoreUnavailableException>().having((e) => e.detail, 'detail', contains('more than'))),
    );
  });

  group('App Store answers in another shape', () {
    test('a name that is not text is the store being unavailable, not a crash', () async {
      await expectLater(
        _stores(200, {
          'results': [
            {'trackName': 5},
          ],
        }).appStore(1),
        _unavailable(Service.appStore),
      );
      await expectLater(_stores(200, 'not json').appStore(1), _unavailable(Service.appStore));
    });

    test('ratings and artwork of another type are left out', () async {
      final app = await _stores(200, {
        'results': [
          {'trackName': 'A', 'userRatingCount': '12', 'artworkUrl512': 3},
        ],
      }).appStore(1);
      expect(app, (name: 'A', ratings: 0, artworkUrl: null));
    });
  });

  test('the advice when a service is down names the field it checks', () {
    expect(Service.gitHubSource.unavailableMessage, contains('check the source code'));
    expect(Service.gitHubSource.unavailableMessage, contains('leave that link empty'));
    expect(Service.gitHubReleases.unavailableMessage, contains('check the download page'));
    expect(Service.gitHubReleases.unavailableMessage, isNot(contains('leave')));
    expect(Service.microsoftStore.unavailableMessage, 'The Microsoft Store could not be reached. Try again later.');
  });
}

/// A chunk of [length] bytes that cannot be read.
class _Unreadable extends ListBase<int> {
  _Unreadable(this.length);

  @override
  int length;

  @override
  int operator [](int index) => throw StateError('the chunk was read');

  @override
  void operator []=(int index, int value) => throw UnsupportedError('read-only');
}
