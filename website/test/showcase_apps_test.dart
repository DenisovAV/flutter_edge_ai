import 'package:fluttergemma_website/showcase/showcase_apps.dart';
import 'package:test/test.dart';

ShowcaseApp _app(String name, List<ShowcaseListing> listings) =>
    ShowcaseApp(name: name, icon: '/images/showcase/$name-1.png', listings: listings);

const _releases = GitHubReleasesListing(
  'owner',
  'repo',
  platforms: {ShowcasePlatform.macos, ShowcasePlatform.windows},
  downloads: 1200,
);

void main() {
  test('the listed apps pass the build check', () {
    expect(() => checkShowcaseApps(showcaseApps), returnsNormally);
  });

  test("an app's platforms come from its listings, in the page's order", () {
    final app = _app('a', const [
      DownloadSiteListing('https://example.com/get', platforms: {ShowcasePlatform.linux}),
      WebAppListing('https://example.com'),
      AppStoreListing('https://apps.apple.com/app/id1', ratings: 1, platforms: {ShowcasePlatform.macos}),
      GooglePlayListing('a.b', installs: 10),
      MicrosoftStoreListing('9WZDNCRFJ3TJ'),
    ]);
    expect(app.platforms, ShowcasePlatform.values.where((p) => p != ShowcasePlatform.ios));
    expect(_app('b', const [GooglePlayListing('a.b', installs: 10)]).platforms, [ShowcasePlatform.android]);
    expect(_app('c', const [AppStoreListing('https://apps.apple.com/app/id1', ratings: 1)]).platforms, [
      ShowcasePlatform.ios,
    ]);
  });

  test('a GitHub Releases listing points at the releases page', () {
    expect(_releases.url, 'https://github.com/owner/repo/releases');
    expect(_releases.downloads, 1200);
    expect(const DownloadSiteListing('https://x.dev', platforms: {ShowcasePlatform.linux}).url, 'https://x.dev');
  });

  test('ordered by installs, then ratings, then GitHub downloads, then by name', () {
    final apps = [
      _app('no figure b', const [WebAppListing('https://b.dev')]),
      _app('releases', const [_releases]),
      _app('few installs', const [GooglePlayListing('a.b', installs: 10)]),
      _app('no figure a', const [MicrosoftStoreListing('9WZDNCRFJ3TJ')]),
      _app('ratings', const [AppStoreListing('https://apps.apple.com/app/id1', ratings: 5000)]),
      _app('many installs', const [GooglePlayListing('c.d', installs: 1000)]),
      _app('play and releases', const [_releases, GooglePlayListing('e.f', installs: 5)]),
    ];
    expect(byDownloads(apps).map((a) => a.name), [
      'many installs',
      'few installs',
      'play and releases',
      'ratings',
      'releases',
      'no figure a',
      'no figure b',
    ]);
  });

  test('the build fails for an app without the figure it is ordered by, or without a listing', () {
    expect(
      () => checkShowcaseApps([
        _app('x', const [AppStoreListing('https://apps.apple.com/app/id1')]),
      ]),
      throwsStateError,
    );
    // On Google Play the App Store ratings are not read.
    expect(
      () => checkShowcaseApps([
        _app('x', const [
          AppStoreListing('https://apps.apple.com/app/id1'),
          GooglePlayListing('a.b', installs: 1),
        ]),
      ]),
      returnsNormally,
    );
    expect(() => checkShowcaseApps([_app('x', const [])]), throwsStateError);
    expect(
      () => checkShowcaseApps([
        _app('x', const [DownloadSiteListing('https://x.dev', platforms: {})]),
      ]),
      throwsStateError,
    );
    expect(
      () => checkShowcaseApps([
        _app('x', const [
          AppStoreListing('https://apps.apple.com/app/id1', ratings: 1, platforms: {ShowcasePlatform.android}),
        ]),
      ]),
      throwsStateError,
    );
  });

  test('a Mac-only App Store listing takes the Mac badge', () {
    expect(const AppStoreListing('u', platforms: {ShowcasePlatform.macos}).macOnly, isTrue);
    expect(const AppStoreListing('u', platforms: {ShowcasePlatform.ios, ShowcasePlatform.macos}).macOnly, isFalse);
  });

  test('the tiers are apart: any ratings come before any GitHub downloads', () {
    final apps = [
      _app('a million downloads', const [
        GitHubReleasesListing('o', 'r', platforms: {ShowcasePlatform.linux}, downloads: 1000000),
      ]),
      _app('one rating', const [AppStoreListing('https://apps.apple.com/app/id1', ratings: 1)]),
      _app('one install', const [GooglePlayListing('a.b', installs: 1)]),
    ];
    expect(byDownloads(apps).map((a) => a.name), ['one install', 'one rating', 'a million downloads']);
  });

  test('an app on the App Store and GitHub Releases is ordered by its ratings', () {
    final both = _app('both', const [
      GitHubReleasesListing('o', 'r', platforms: {ShowcasePlatform.macos}, downloads: 1000000),
      AppStoreListing('https://apps.apple.com/app/id1', ratings: 3),
    ]);
    final apps = [
      _app('more ratings', const [AppStoreListing('https://apps.apple.com/app/id2', ratings: 4)]),
      both,
    ];
    expect(byDownloads(apps).map((a) => a.name), ['more ratings', 'both']);
    // Without its ratings the build fails, even with the downloads.
    expect(
      () => checkShowcaseApps([
        _app('x', const [
          GitHubReleasesListing('o', 'r', platforms: {ShowcasePlatform.macos}, downloads: 1),
          AppStoreListing('https://apps.apple.com/app/id1'),
        ]),
      ]),
      throwsStateError,
    );
  });

  test('a download site listed before GitHub Releases leaves the downloads as the figure', () {
    final app = _app('site first', const [
      DownloadSiteListing('https://x.dev/get', platforms: {ShowcasePlatform.windows}),
      GitHubReleasesListing('o', 'r', platforms: {ShowcasePlatform.linux}, downloads: 50),
    ]);
    expect(app.gitHubReleases?.downloads, 50);
    final apps = [
      _app('fewer', const [
        GitHubReleasesListing('o', 's', platforms: {ShowcasePlatform.linux}, downloads: 40),
      ]),
      app,
    ];
    expect(byDownloads(apps).map((a) => a.name), ['site first', 'fewer']);
  });

  test('the build fails for a link that is not https, a bad repository or a site on GitHub', () {
    for (final listing in const <ShowcaseListing>[
      WebAppListing('http://x.dev'),
      DownloadSiteListing('x.dev/get', platforms: {ShowcasePlatform.linux}),
      AppStoreListing('https:///app/id1', ratings: 1),
      GitHubReleasesListing('o', '..', platforms: {ShowcasePlatform.linux}, downloads: 1),
      GitHubReleasesListing('-o', 'r', platforms: {ShowcasePlatform.linux}, downloads: 1),
      GitHubReleasesListing('o', 'r/x', platforms: {ShowcasePlatform.linux}, downloads: 1),
      GitHubReleasesListing('o', '.', platforms: {ShowcasePlatform.linux}, downloads: 1),
      GitHubReleasesListing('o', 'r.git', platforms: {ShowcasePlatform.linux}, downloads: 1),
      GitHubReleasesListing('o-', 'r', platforms: {ShowcasePlatform.linux}, downloads: 1),
      DownloadSiteListing('https://github.com/o/r/releases', platforms: {ShowcasePlatform.linux}),
      DownloadSiteListing('https://www.github.com/o/r', platforms: {ShowcasePlatform.linux}),
    ]) {
      expect(
        () => checkShowcaseApps([
          _app('x', [listing]),
        ]),
        throwsStateError,
        reason: listing.url,
      );
    }
  });
}
