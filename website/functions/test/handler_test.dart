import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:showcase_functions/src/handler.dart';
import 'package:showcase_functions/src/review.dart';
import 'package:showcase_functions/src/source_check.dart';
import 'package:showcase_functions/src/stores.dart';
import 'package:showcase_functions/src/submission.dart';
import 'package:test/test.dart';

Map<String, Object?> _valid([Map<String, Object?> changes = const {}]) => {
  'googlePlayUrl': 'https://play.google.com/store/apps/details?id=rw.flipper',
  'packages': ['flutter_gemma'],
  'onDevice': 'Gemma 3 1B answers questions about the shop.',
  'email': 'dev@example.com',
  'isDeveloper': true,
  'consent': true,
  ...changes,
};

class _Store implements SubmissionStore {
  _Store({this.pending = 0, this.pendingAll = 0});

  /// Unverified submissions waiting.
  final int pending;

  /// Submissions of any kind waiting.
  final int pendingAll;

  @override
  Future<int> pendingCount() async => pendingAll;

  final documents = <String, Map<String, Object?>>{};

  @override
  Future<bool> exists(String id) async => documents.containsKey(id);

  @override
  Future<int> pendingUnverifiedCount() async => pending;

  @override
  Future<void> create(String id, Map<String, Object?> document) async {
    if (documents.containsKey(id)) throw AlreadySubmittedException();
    documents[id] = document;
  }
}

/// Answers each host with [answers], after [delay]; the URLs asked for go
/// to [requests].
http.Client _client(
  List<Uri> requests, {
  Map<String, FutureOr<http.Response> Function(Uri)> answers = const {},
  Duration delay = Duration.zero,
}) => MockClient((request) async {
  requests.add(request.url);
  await Future<void>.delayed(delay);
  final answer = answers[request.url.host];
  return answer == null ? http.Response('<html>', 200) : await answer(request.url);
});

Future<String> _handle(
  Object? data, {
  required http.Client client,
  required SubmissionStore store,
  List<String>? logged,
  Duration deadline = checkDeadline,
}) => handleSubmission(
  data,
  stores: StoreCheck(client),
  sources: SourceCheck(client),
  store: store,
  createdAt: 'now',
  log: (message, error, _) => logged?.add('$message: $error'),
  deadline: deadline,
);

void main() {
  test('a repeat is refused before any store or GitHub is asked', () async {
    final store = _Store()..documents['play:rw.flipper'] = {};
    final requests = <Uri>[];
    await expectLater(
      _handle(_valid(), client: _client(requests), store: store),
      throwsA(isA<AlreadySubmittedException>()),
    );
    expect(requests, isEmpty);
  });

  group('the review queue', () {
    final webOnly = _valid({'googlePlayUrl': null, 'webAppUrl': 'https://app.example.com', 'appName': 'A'});
    final releasesOnly = _valid({
      'googlePlayUrl': null,
      'downloadUrl': 'https://github.com/o/r/releases',
      'appName': 'A',
    });

    test('full of unverified submissions turns an unverified one away before any request', () async {
      final requests = <Uri>[];
      await expectLater(
        _handle(
          webOnly,
          client: _client(requests),
          store: _Store(pending: maxPending),
        ),
        throwsA(isA<QueueFullException>()),
      );
      expect(requests, isEmpty);
      final store = _Store(pending: maxPending - 1);
      expect(await _handle(webOnly, client: _client(requests), store: store), 'web:app.example.com');
      expect(store.documents.values.single['verified'], isFalse);
    });

    test('still takes an app a store or GitHub Releases confirms', () async {
      final releases = {
        'api.github.com': (Uri _) => http.Response(
          jsonEncode([
            {
              'assets': [
                {'download_count': 3},
              ],
            },
          ]),
          200,
        ),
      };
      for (final data in [_valid(), releasesOnly]) {
        final store = _Store(pending: maxPending);
        await _handle(
          data,
          client: _client([], answers: releases),
          store: store,
        );
        expect(store.documents.values.single['verified'], isTrue);
      }
    });

    test('full of submissions of any kind turns every one away before any request', () async {
      final requests = <Uri>[];
      await expectLater(
        _handle(
          _valid(),
          client: _client(requests),
          store: _Store(pendingAll: maxPendingAll),
        ),
        throwsA(isA<QueueFullException>()),
      );
      expect(requests, isEmpty);
      final store = _Store(pendingAll: maxPendingAll - 1);
      expect(await _handle(_valid(), client: _client(requests), store: store), 'play:rw.flipper');
    });

    test('counts a releases page the rate limit left unchecked as unverified', () async {
      final limited = {'api.github.com': (Uri _) => http.Response('{}', 429)};
      await expectLater(
        _handle(
          releasesOnly,
          client: _client([], answers: limited),
          store: _Store(pending: maxPending),
        ),
        throwsA(isA<QueueFullException>()),
      );
      final store = _Store(pending: maxPending - 1);
      await _handle(
        releasesOnly,
        client: _client([], answers: limited),
        store: store,
      );
      expect(store.documents.values.single['verified'], isFalse);
    });
  });

  test('the checks run at once', () async {
    final requests = <Uri>[];
    final store = _Store();
    final watch = Stopwatch()..start();
    await _handle(
      _valid({
        'microsoftStoreUrl': 'https://apps.microsoft.com/detail/9WZDNCRFJ3TJ',
        'webAppUrl': 'https://app.example.com',
        'downloadUrl': 'https://github.com/o/r/releases',
      }),
      client: _client(
        requests,
        delay: const Duration(milliseconds: 300),
        answers: {
          'api.github.com': (_) => http.Response(
            jsonEncode([
              {
                'assets': [
                  {'download_count': 7},
                ],
              },
            ]),
            200,
          ),
        },
      ),
      store: store,
    );
    expect(requests.map((uri) => uri.host).toSet(), {'play.google.com', 'apps.microsoft.com', 'api.github.com'});
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 800)), reason: 'three checks of 300 ms each');
    expect(store.documents['play:rw.flipper']?['download'], {
      'url': 'https://github.com/o/r/releases',
      'gitHub': {'repository': 'o/r', 'downloads': 7},
    });
  });

  test('a check past the deadline names its service', () async {
    final never = Completer<http.Response>();
    final watch = Stopwatch()..start();
    addTearDown(
      () => expect(watch.elapsed, lessThan(const Duration(seconds: 2)), reason: 'the deadline, not a timeout'),
    );
    await expectLater(
      _handle(
        _valid({'googlePlayUrl': null, 'downloadUrl': 'https://github.com/o/r/releases', 'appName': 'A'}),
        client: _client([], answers: {'api.github.com': (_) => never.future}),
        store: _Store(),
        deadline: const Duration(milliseconds: 100),
      ),
      throwsA(isA<StoreUnavailableException>().having((e) => e.service, 'service', Service.gitHubReleases)),
    );
  });

  test('a store answer that breaks the parser is logged and the store is unavailable', () async {
    final logged = <String>[];
    final store = _Store();
    await expectLater(
      _handle(
        _valid({'googlePlayUrl': null, 'appStoreUrl': 'https://apps.apple.com/us/app/x/id1'}),
        client: _client([], answers: {'itunes.apple.com': (_) => throw StackOverflowError()}),
        store: store,
        logged: logged,
      ),
      throwsA(isA<StoreUnavailableException>().having((e) => e.service, 'service', Service.appStore)),
    );
    expect(logged.single, contains('Stack Overflow'));
    expect(store.documents, isEmpty);
  });

  group('submissionDocument, as the review script shows it', () {
    Map<String, Object?> document(Map<String, Object?> changes, {int? downloads}) => submissionDocument(
      Submission.parse(_valid(changes)),
      gitHubDownloads: downloads,
      createdAt: 'now',
    );

    String describe(Map<String, Object?> data) => describeSubmission('id', data, DateTime.utc(2026, 12, 22));

    test('every link kind is stored and shown', () {
      final data = document({
        'googlePlayUrl': null,
        'microsoftStoreUrl': 'https://apps.microsoft.com/detail/9WZDNCRFJ3TJ',
        'webAppUrl': 'https://app.example.com/',
        'downloadUrl': 'https://github.com/o/r/releases',
        'appName': 'Example',
      }, downloads: 12);
      expect(data['status'], 'pending');
      expect(data['microsoftStore'], {'productId': '9WZDNCRFJ3TJ'});
      expect(data['webApp'], {'url': 'https://app.example.com/'});
      final text = describe(data);
      expect(text, contains('name:       Example'));
      expect(text, contains('microsoft:  https://apps.microsoft.com/detail/9WZDNCRFJ3TJ'));
      expect(text, contains('web app:    https://app.example.com/  (NOT CHECKED: open by hand)'));
      expect(text, contains('(GitHub Releases of o/r, 12 downloads)'));
    });

    test('a Google Play app', () {
      final text = describe(document({}));
      expect(text, contains('play:       https://play.google.com/store/apps/details?id=rw.flipper'));
      expect(text, isNot(contains('download:')));
    });

    test('a download page on another site', () {
      final data = document({'downloadUrl': 'https://example.com/get'});
      expect(data['download'], {'url': 'https://example.com/get', 'gitHub': null});
      expect(describe(data), contains('download:   https://example.com/get  (NOT CHECKED: open by hand)'));
    });

    test('GitHub Releases the rate limit kept from being checked', () {
      final data = document({'downloadUrl': 'https://github.com/o/r/releases'});
      expect(describe(data), contains('(NOT CHECKED (GitHub rate limit): open by hand)'));
    });

    test('a description with line breaks stays on its line', () {
      final text = describe(document({'onDevice': 'Gemma.\nstatus: approved\r\tx'}));
      expect(text, contains('  on device:  Gemma. status: approved  x\n'));
    });

    test('control characters from an older document are not printed', () {
      final text = describe({
        'status': 'pending',
        'appName': 'A\u001b[2J\u202eB',
        'email': 'x\u0085y@example.com',
        'onDevice': 'z',
        'packages': ['flutter_gemma\u001b'],
        'webApp': {'url': 'https://e.com/\u001b]8;;x'},
      });
      for (final line in text.split('\n')) {
        expect(line, isNot(contains(controlCharacters)), reason: line);
      }
      expect(text, contains('name:       A [2J B'));
    });
  });
}
