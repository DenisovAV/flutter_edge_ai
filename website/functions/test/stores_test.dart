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

Matcher _unavailable(String service) =>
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
      await expectLater(_stores(503, '').microsoftStore('9WZDNCRFJ3TJ'), _unavailable('The Microsoft Store'));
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

    test('a rate-limited API is GitHub being unavailable, not a refusal', () async {
      await expectLater(_stores(403, '{}').gitHubReleases('a', 'b'), _unavailable('GitHub Releases'));
    });
  });
}
