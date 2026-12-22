import 'dart:convert';

import 'package:http/http.dart' as http;

import 'submission.dart';

/// A store or GitHub did not answer as expected, so the submission could not
/// be checked. [service] is named to the person; [detail] only in the log.
class StoreUnavailableException implements Exception {
  StoreUnavailableException(this.service, this.detail);

  final String service;

  final String detail;

  @override
  String toString() => 'StoreUnavailableException: $service: $detail';
}

/// What the App Store says about an app, from the iTunes Lookup API.
typedef AppStoreApp = ({String name, int ratings, String? artworkUrl});

/// Looks the app up in the stores its links name, and throws
/// [SubmissionException] when a store does not have it.
class StoreCheck {
  StoreCheck(this._client);

  final http.Client _client;

  static const _timeout = Duration(seconds: 10);

  /// Google Play has no public API: its details page answers 404 for an id
  /// it does not list.
  Future<void> googlePlay(String applicationId) async {
    final uri = Uri.https('play.google.com', '/store/apps/details', {'id': applicationId, 'hl': 'en'});
    final response = await _client.get(uri).timeout(_timeout);
    if (response.statusCode == 404) throw SubmissionException('Google Play has no app $applicationId.');
    if (response.statusCode != 200) {
      throw StoreUnavailableException('Google Play', 'answered ${response.statusCode} for $applicationId');
    }
  }

  /// [country] is the storefront from the link; the lookup only finds an app
  /// in a storefront that sells it, and defaults to the US one.
  Future<AppStoreApp> appStore(int id, {String? country}) async {
    final uri = Uri.https('itunes.apple.com', '/lookup', {'id': '$id', 'country': ?country});
    final response = await _client.get(uri).timeout(_timeout);
    if (response.statusCode != 200) {
      throw StoreUnavailableException('The App Store', 'the iTunes Lookup API answered ${response.statusCode} for $id');
    }
    final body = jsonDecode(response.body);
    if (body case {'results': [final Map<String, Object?> app, ...]}) {
      return (
        name: app['trackName'] as String,
        ratings: (app['userRatingCount'] as num?)?.toInt() ?? 0,
        artworkUrl: app['artworkUrl512'] as String?,
      );
    }
    throw SubmissionException('The App Store has no app id$id${country == null ? '' : ' in the $country storefront'}.');
  }

  /// The store's page answers 404 or 410 (after a redirect to its "not
  /// found" page) for an id it does not list.
  Future<void> microsoftStore(String productId) async {
    final uri = Uri.https('apps.microsoft.com', '/detail/$productId', {'hl': 'en-US', 'gl': 'US'});
    final response = await _client.get(uri).timeout(_timeout);
    if (response.statusCode == 404 || response.statusCode == 410) {
      throw SubmissionException('The Microsoft Store has no app $productId.');
    }
    if (response.statusCode != 200) {
      throw StoreUnavailableException('The Microsoft Store', 'answered ${response.statusCode} for $productId');
    }
  }

  /// The sum of `download_count` over the assets of the repository's latest
  /// 100 releases, from the GitHub API. A repository without a release is
  /// not a download page.
  Future<int> gitHubReleases(String owner, String repo) async {
    final uri = Uri.https('api.github.com', '/repos/$owner/$repo/releases', {'per_page': '100'});
    final response = await _client
        .get(uri, headers: {'accept': 'application/vnd.github+json', 'user-agent': 'flutteredge.ai-showcase'})
        .timeout(_timeout);
    if (response.statusCode == 404) throw SubmissionException('GitHub has no public repository $owner/$repo.');
    if (response.statusCode != 200) {
      throw StoreUnavailableException('GitHub Releases', 'the releases API answered ${response.statusCode}');
    }
    final releases = jsonDecode(response.body);
    if (releases is! List || releases.isEmpty) throw SubmissionException('$owner/$repo has no releases on GitHub.');
    var downloads = 0;
    for (final release in releases) {
      if (release case {'assets': final List<Object?> assets}) {
        for (final asset in assets) {
          if (asset case {'download_count': final num count}) downloads += count.toInt();
        }
      }
    }
    return downloads;
  }
}
