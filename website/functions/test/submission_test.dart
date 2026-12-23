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

Matcher _refused(String message) =>
    throwsA(isA<SubmissionException>().having((e) => e.message, 'message', contains(message)));

void main() {
  test('a Google Play submission', () {
    final s = Submission.parse(_valid());
    expect(s.googlePlayId, 'rw.flipper');
    expect(s.appStoreId, isNull);
    expect(s.documentId, 'play:rw.flipper');
    expect(s.packages, {'flutter_gemma'});
  });

  test('an App Store submission takes the id and the storefront', () {
    final s = Submission.parse(
      _valid({'googlePlayUrl': null, 'appStoreUrl': 'https://apps.apple.com/us/app/homiletics/id1591978405'}),
    );
    expect(s.appStoreId, 1591978405);
    expect(s.appStoreCountry, 'us');
    expect(s.documentId, 'appstore:1591978405');
  });

  test('an App Store link without a storefront', () {
    final s = Submission.parse(_valid({'appStoreUrl': 'https://apps.apple.com/app/homiletics/id1591978405'}));
    expect(s.appStoreCountry, isNull);
    // The Google Play id names the document when both links are given.
    expect(s.documentId, 'play:rw.flipper');
  });

  test('an optional GitHub link', () {
    expect(Submission.parse(_valid()).source, isNull);
    final s = Submission.parse(_valid({'sourceUrl': 'https://github.com/yegobox/flipper'}));
    expect(s.source?.owner, 'yegobox');
    expect(s.source?.repo, 'flipper');
    expect(() => Submission.parse(_valid({'sourceUrl': 'https://example.com/x'})), _refused('GitHub link'));
  });

  test('blank text counts as missing and is trimmed', () {
    final s = Submission.parse(_valid({'appName': '   ', 'email': '  dev@example.com '}));
    expect(s.appName, isNull);
    expect(s.email, 'dev@example.com');
  });

  test('refuses a request without any link', () {
    expect(() => Submission.parse(_valid({'googlePlayUrl': ' '})), _refused('at least one link'));
  });

  test('a Microsoft Store submission takes the product id, upper case', () {
    for (final url in [
      'https://apps.microsoft.com/detail/9wzdncrfj3tj?hl=en-US&gl=US',
      'https://apps.microsoft.com/store/detail/netflix/9WZDNCRFJ3TJ',
    ]) {
      final s = Submission.parse(_valid({'googlePlayUrl': null, 'microsoftStoreUrl': url, 'appName': 'Netflix'}));
      expect(s.microsoftStoreId, '9WZDNCRFJ3TJ', reason: url);
      expect(s.documentId, 'microsoft:9WZDNCRFJ3TJ');
    }
    expect(
      Submission.parse(
        _valid({
          'googlePlayUrl': null,
          'microsoftStoreUrl': 'https://apps.microsoft.com/detail/XPDC2RH70K22MN',
          'appName': 'Example',
        }),
      ).microsoftStoreId,
      'XPDC2RH70K22MN',
    );
  });

  test('refuses links that are not Microsoft Store details pages', () {
    for (final url in [
      'http://apps.microsoft.com/detail/9WZDNCRFJ3TJ',
      'https://apps.microsoft.com.evil.example/detail/9WZDNCRFJ3TJ',
      'https://www.microsoft.com/store/apps/9WZDNCRFJ3TJ',
      'https://apps.microsoft.com/search?query=netflix',
      'https://apps.microsoft.com/detail/netflix',
      'https://apps.microsoft.com/detail/9WZDNCRFJ3T',
    ]) {
      expect(() => Submission.parse(_valid({'microsoftStoreUrl': url})), _refused('Microsoft Store link'), reason: url);
    }
  });

  test('a GitHub Releases download page', () {
    for (final url in [
      'https://github.com/bixat/bixAI-Releases/releases',
      'https://github.com/bixat/bixAI-Releases/releases/tag/v1.0.3',
    ]) {
      final s = Submission.parse(_valid({'googlePlayUrl': null, 'downloadUrl': url, 'appName': 'bixAI'}));
      final download = s.download as GitHubReleases;
      expect((download.owner, download.repo), ('bixat', 'bixAI-Releases'), reason: url);
      expect('${download.url}', 'https://github.com/bixat/bixAI-Releases/releases');
      expect(s.documentId, 'github:bixat:bixai-releases');
    }
  });

  test('a GitHub link that is not a releases page is refused as a download page', () {
    for (final url in [
      'https://github.com/bixat/BixAI',
      'https://github.com/bixat/BixAI/blob/main/README.md',
      'https://github.com/bixat',
    ]) {
      expect(() => Submission.parse(_valid({'downloadUrl': url})), _refused('/releases'), reason: url);
    }
  });

  test('another https download page or a web app is taken as it is, for review by hand', () {
    final download = Submission.parse(
      _valid({'googlePlayUrl': null, 'downloadUrl': 'https://Example.com/get/', 'appName': 'Example'}),
    );
    expect(download.download, isA<DownloadSite>());
    expect(download.documentId, 'download:${Uri.encodeComponent('example.com/get')}');
    expect(download.documentId, isNot(contains('/')));

    final web = Submission.parse(
      _valid({'googlePlayUrl': null, 'webAppUrl': 'https://app.example.com', 'appName': 'X'}),
    );
    expect('${web.webAppUrl}', 'https://app.example.com');
    expect(web.documentId, 'web:app.example.com');
  });

  test("without a store link the app's name is needed", () {
    final noStore = {'googlePlayUrl': null, 'webAppUrl': 'https://app.example.com'};
    expect(() => Submission.parse(_valid(noStore)), _refused("the app's name"));
    expect(Submission.parse(_valid({...noStore, 'appName': 'Example'})).appName, 'Example');
    // A store has the name.
    expect(Submission.parse(_valid()).appName, isNull);
  });

  test('refuses a web app or download page that is not https', () {
    for (final url in ['http://example.com', 'ftp://example.com/app', 'example.com', 'https://user:pw@example.com']) {
      expect(() => Submission.parse(_valid({'webAppUrl': url})), _refused('web app link'), reason: url);
      expect(() => Submission.parse(_valid({'downloadUrl': url})), _refused('download page link'), reason: url);
    }
  });

  test('the document id follows the form: a store, then the web app, then the download page', () {
    final s = Submission.parse(
      _valid({
        'googlePlayUrl': null,
        'microsoftStoreUrl': 'https://apps.microsoft.com/detail/9WZDNCRFJ3TJ',
        'downloadUrl': 'https://github.com/bixat/bixAI-Releases/releases',
        'webAppUrl': 'https://app.example.com',
        'appName': 'Example',
      }),
    );
    expect(s.documentId, 'microsoft:9WZDNCRFJ3TJ');
    expect(
      Submission.parse(
        _valid({
          'googlePlayUrl': null,
          'downloadUrl': 'https://example.com/get',
          'webAppUrl': 'https://app.example.com',
          'appName': 'Example',
        }),
      ).documentId,
      'web:app.example.com',
    );
  });

  test('refuses links that are not store details pages', () {
    for (final url in [
      'http://play.google.com/store/apps/details?id=rw.flipper',
      'https://play.google.com.evil.example/store/apps/details?id=rw.flipper',
      'https://play.google.com/store/apps/dev?id=123',
      'https://play.google.com/store/apps/details?id=flipper',
      'https://play.google.com/store/apps/details?id=rw.1flipper',
    ]) {
      expect(() => Submission.parse(_valid({'googlePlayUrl': url})), _refused('Google Play link'), reason: url);
    }
    for (final url in [
      'https://apps.apple.com/us/developer/thirteen-one/id1591978405',
      'https://apps.apple.com.evil.example/us/app/x/id1',
      'https://apps.apple.com/us/app/homiletics',
    ]) {
      expect(() => Submission.parse(_valid({'appStoreUrl': url})), _refused('App Store link'), reason: url);
    }
  });

  test('refuses packages outside the showcase', () {
    expect(() => Submission.parse(_valid({'packages': []})), _refused('Choose'));
    expect(
      () => Submission.parse(
        _valid({
          'packages': ['tflite_flutter'],
        }),
      ),
      _refused('Choose'),
    );
    expect(() => Submission.parse(_valid({'packages': 'flutter_gemma'})), _refused('Choose'));
  });

  test('refuses a missing description, a bad email and unticked boxes', () {
    expect(() => Submission.parse(_valid({'onDevice': ''})), _refused('runs on the device'));
    expect(() => Submission.parse(_valid({'email': 'not an email'})), _refused('email'));
    expect(() => Submission.parse(_valid({'isDeveloper': 'yes'})), _refused('developer or publisher'));
    expect(() => Submission.parse(_valid({'consent': false})), _refused('Agree'));
  });

  test('refuses text over its limit and values that are not text', () {
    expect(() => Submission.parse(_valid({'onDevice': 'x' * 501})), _refused('longer than 500'));
    expect(() => Submission.parse(_valid({'appName': 42})), _refused('appName should be text'));
    expect(() => Submission.parse('not a map'), _refused('no fields'));
  });

  group('control characters', () {
    test('are refused in every text field', () {
      for (final field in ['appName', 'email', 'onDevice', 'googlePlayUrl', 'webAppUrl', 'sourceUrl']) {
        for (final character in ['\u001b', '\u0085', '\u202e']) {
          final value = switch (field) {
            'email' => 'dev${character}x@example.com',
            'googlePlayUrl' => 'https://play.google.com/store/apps/details?id=rw.fl${character}ipper',
            'webAppUrl' || 'sourceUrl' => 'https://example.com/a${character}b',
            _ => 'A${character}B',
          };
          expect(
            () => Submission.parse(_valid({field: value})),
            _refused('$field has control characters'),
            reason: '$field ${character.codeUnitAt(0).toRadixString(16)}',
          );
        }
      }
    });

    test('a line break is refused in a one-line field and kept in the description', () {
      expect(() => Submission.parse(_valid({'appName': 'A\nstatus: approved'})), _refused('appName has control'));
      expect(
        Submission.parse(_valid({'onDevice': 'Gemma 3 1B.\nOffline\ttoo.'})).onDevice,
        'Gemma 3 1B.\nOffline\ttoo.',
      );
      expect(() => Submission.parse(_valid({'onDevice': 'Gemma\u001b[2J'})), _refused('onDevice has control'));
    });
  });

  test('the same site typed differently is one document', () {
    String id(String url) =>
        Submission.parse(_valid({'googlePlayUrl': null, 'webAppUrl': url, 'appName': 'A'})).documentId;
    final expected = 'web:${Uri.encodeComponent('example.com/app')}';
    for (final url in [
      'https://example.com/app',
      'https://Example.COM/app/',
      'https://www.example.com/app',
      'https://example.com/app?utm_source=x',
      'https://example.com/app#top',
      'https://example.com:443/app',
    ]) {
      expect(id(url), expected, reason: url);
    }
    expect(id('https://example.com:8443/app'), isNot(expected));
    expect(id('https://example.com/App'), isNot(expected));
  });

  test('a web app wins over a download page on another site, as in the form', () {
    final s = Submission.parse(
      _valid({
        'googlePlayUrl': null,
        'downloadUrl': 'https://github.com/o/r/releases',
        'webAppUrl': 'https://app.example.com',
        'appName': 'A',
      }),
    );
    expect(s.documentId, 'web:app.example.com');
  });

  test('a store or GitHub link in the web app or download field names the right field', () {
    final cases = {
      'https://play.google.com/store/apps/details?id=a.b':
          'that is a Google Play link: put it in the Google Play field',
      'https://apps.apple.com/us/app/x/id1': 'that is a App Store link: put it in the App Store field',
      'https://apps.microsoft.com/detail/9WZDNCRFJ3TJ':
          'that is a Microsoft Store link: put it in the Microsoft Store field',
    };
    for (final MapEntry(key: url, value: message) in cases.entries) {
      for (final (field, prefix) in [('webAppUrl', 'Web app'), ('downloadUrl', 'Download page')]) {
        expect(
          () => Submission.parse(_valid({'googlePlayUrl': null, field: url, 'appName': 'A'})),
          _refused('$prefix: $message'),
          reason: '$field $url',
        );
      }
    }
    expect(
      () => Submission.parse(_valid({'webAppUrl': 'https://github.com/o/r'})),
      _refused('Web app: a GitHub link goes in the download page field'),
    );
    expect(Submission.parse(_valid({'webAppUrl': 'https://o.github.io/app/'})).webAppUrl?.host, 'o.github.io');
  });

  test('a GitHub download link to a .git name is refused', () {
    expect(
      () => Submission.parse(_valid({'downloadUrl': 'https://github.com/o/r.git/releases'})),
      _refused('Download page: a GitHub link should look like'),
    );
  });

  test('the Microsoft Store does not give a name, so one is needed with it', () {
    expect(
      () => Submission.parse(
        _valid({'googlePlayUrl': null, 'microsoftStoreUrl': 'https://apps.microsoft.com/detail/9WZDNCRFJ3TJ'}),
      ),
      _refused("Give the app's name"),
    );
  });

  test("the app's name is needed with only a GitHub Releases page or only a site", () {
    for (final url in ['https://github.com/o/r/releases', 'https://example.com/get']) {
      expect(
        () => Submission.parse(_valid({'googlePlayUrl': null, 'downloadUrl': url})),
        _refused("Give the app's name"),
      );
      expect(
        Submission.parse(_valid({'googlePlayUrl': null, 'downloadUrl': url, 'appName': 'A'})).appName,
        'A',
      );
    }
  });
}
