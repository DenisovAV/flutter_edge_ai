import 'dart:convert';

import 'package:http/http.dart' as http;

import 'fetch.dart';
import 'submission.dart';

/// What a submission is checked against, and the form field it came from.
enum Service {
  googlePlay('Google Play'),
  appStore('The App Store'),
  microsoftStore('The Microsoft Store'),
  gitHubReleases('GitHub'),
  gitHubSource('GitHub');

  const Service(this.label);

  /// The service's name in a message to the person.
  final String label;

  /// What the person is told when this service could not be reached.
  String get unavailableMessage => switch (this) {
    gitHubSource => 'GitHub could not be reached to check the source code. Try again later, or leave that link empty.',
    gitHubReleases => 'GitHub could not be reached to check the download page. Try again later.',
    _ => '$label could not be reached. Try again later.',
  };
}

/// A store or GitHub did not answer as expected, so the submission could not
/// be checked. [service] is named to the person; [detail] only in the log.
class StoreUnavailableException implements Exception {
  StoreUnavailableException(this.service, this.detail);

  final Service service;

  final String detail;

  @override
  String toString() => 'StoreUnavailableException: ${service.name}: $detail';
}

/// What the App Store says about an app, from the iTunes Lookup API.
typedef AppStoreApp = ({String name, int ratings, String? artworkUrl});

/// Looks the app up in the stores its links name, and throws
/// [SubmissionException] when a store does not have it.
class StoreCheck {
  StoreCheck(this._client);

  final http.Client _client;

  static const _timeout = Duration(seconds: 10);

  static const _gitHubHeaders = {'accept': 'application/vnd.github+json', 'user-agent': 'flutteredge.ai-showcase'};

  /// Release pages read at most, 100 releases each.
  static const maxReleasePages = 10;

  /// Google Play has no public API: its details page answers 404 for an id
  /// it does not list.
  Future<void> googlePlay(String applicationId) async {
    final uri = Uri.https('play.google.com', '/store/apps/details', {'id': applicationId, 'hl': 'en'});
    final response = await _get(Service.googlePlay, uri, readBody: false);
    if (response.statusCode == 404) throw SubmissionException('Google Play has no app $applicationId.');
    if (response.statusCode != 200) {
      throw StoreUnavailableException(Service.googlePlay, 'answered ${response.statusCode} for $applicationId');
    }
  }

  /// [country] is the storefront from the link; the lookup only finds an app
  /// in a storefront that sells it, and defaults to the US one.
  Future<AppStoreApp> appStore(int id, {String? country}) async {
    final uri = Uri.https('itunes.apple.com', '/lookup', {'id': '$id', 'country': ?country});
    final response = await _get(Service.appStore, uri);
    if (response.statusCode != 200) {
      throw StoreUnavailableException(
        Service.appStore,
        'the iTunes Lookup API answered ${response.statusCode} for $id',
      );
    }
    final body = _json(Service.appStore, response);
    if (body case {'results': [final Map<String, Object?> app, ...]}) {
      if (app case {'trackName': final String name}) {
        return (
          name: name,
          ratings: switch (app['userRatingCount']) {
            final num count => count.toInt(),
            _ => 0,
          },
          artworkUrl: switch (app['artworkUrl512']) {
            final String url => url,
            _ => null,
          },
        );
      }
      throw StoreUnavailableException(Service.appStore, 'the lookup for $id has no trackName');
    }
    throw SubmissionException('The App Store has no app id$id${country == null ? '' : ' in the $country storefront'}.');
  }

  /// The store's page answers 404 or 410 (after a redirect to its "not
  /// found" page) for an id it does not list.
  Future<void> microsoftStore(String productId) async {
    final uri = Uri.https('apps.microsoft.com', '/detail/$productId', {'hl': 'en-US', 'gl': 'US'});
    final response = await _get(Service.microsoftStore, uri, readBody: false);
    if (response.statusCode == 404 || response.statusCode == 410) {
      throw SubmissionException('The Microsoft Store has no app $productId.');
    }
    if (response.statusCode != 200) {
      throw StoreUnavailableException(Service.microsoftStore, 'answered ${response.statusCode} for $productId');
    }
  }

  /// The sum of `download_count` over the assets of every release of the
  /// repository (up to [maxReleasePages] pages of 100), from the GitHub API.
  /// A repository without a release is not a download page.
  ///
  /// Null when GitHub's rate limit for unauthenticated requests (60 an hour
  /// per address) is spent: the submission is then stored unchecked and the
  /// review opens the page by hand, since the function has no token.
  Future<int?> gitHubReleases(String owner, String repo) async {
    var downloads = 0;
    Uri? page = Uri.https('api.github.com', '/repos/$owner/$repo/releases', {'per_page': '100'});
    for (var pages = 0; page != null && pages < maxReleasePages; pages++) {
      final response = await _get(Service.gitHubReleases, page, headers: _gitHubHeaders);
      if (isGitHubRateLimited(response)) return null;
      if (response.statusCode == 404) {
        throw SubmissionException('Download page: GitHub has no public repository $owner/$repo.');
      }
      if (response.statusCode != 200) {
        throw StoreUnavailableException(Service.gitHubReleases, 'the releases API answered ${response.statusCode}');
      }
      final releases = _json(Service.gitHubReleases, response);
      if (releases is! List) {
        throw StoreUnavailableException(Service.gitHubReleases, 'the releases API answered something not a list');
      }
      if (releases.isEmpty && pages == 0) {
        throw SubmissionException('Download page: $owner/$repo has no releases on GitHub.');
      }
      for (final release in releases) {
        if (release case {'assets': final List<Object?> assets}) {
          for (final asset in assets) {
            if (asset case {'download_count': final num count}) downloads += count.toInt();
          }
        }
      }
      page = _nextPage(response.headers['link']);
    }
    return downloads;
  }

  Future<Fetched> _get(Service service, Uri uri, {Map<String, String> headers = const {}, bool readBody = true}) async {
    try {
      return await fetch(_client, uri, headers: headers, maxBytes: maxApiBytes, readBody: readBody).timeout(_timeout);
    } on BodyTooLargeException catch (e) {
      throw StoreUnavailableException(service, '$e');
    }
  }

  static Object? _json(Service service, Fetched response) {
    try {
      return jsonDecode(response.body);
    } on FormatException catch (e) {
      throw StoreUnavailableException(service, 'answered something not JSON: ${e.message}');
    }
  }

  /// The `rel="next"` page of a GitHub `Link` header, only on the API's own
  /// host.
  static Uri? _nextPage(String? link) {
    if (link == null) return null;
    for (final part in link.split(',')) {
      final match = RegExp(r'^\s*<([^>]+)>\s*;\s*rel="next"\s*$').firstMatch(part);
      final uri = match == null ? null : Uri.tryParse(match.group(1)!);
      if (uri != null && uri.scheme == 'https' && uri.host == 'api.github.com') return uri;
    }
    return null;
  }
}

/// GitHub's answer when the rate limit is spent: 429, or 403 with no
/// requests left or a `retry-after` (the secondary limit).
bool isGitHubRateLimited(Fetched response) =>
    response.statusCode == 429 ||
    (response.statusCode == 403 &&
        (response.headers['x-ratelimit-remaining'] == '0' || response.headers.containsKey('retry-after')));
