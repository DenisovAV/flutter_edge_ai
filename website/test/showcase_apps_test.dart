import 'package:fluttergemma_website/showcase/showcase_apps.dart';
import 'package:test/test.dart';

ShowcaseApp _app(String name, List<ShowcaseListing> listings) =>
    ShowcaseApp(name: name, icon: '/images/showcase/$name-1.png', listings: listings);

const _releases = DownloadListing.gitHubReleases(
  'owner/repo',
  platforms: {ShowcasePlatform.macos, ShowcasePlatform.windows},
  downloads: 1200,
);

void main() {
  test('the listed apps pass the build check', () {
    expect(() => checkShowcaseApps(showcaseApps), returnsNormally);
  });

  test("an app's platforms come from its listings, in the page's order", () {
    final app = _app('a', const [
      DownloadListing.site('https://example.com/get', platforms: {ShowcasePlatform.linux}),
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
    expect(_releases.gitHubDownloads, 1200);
    expect(const DownloadListing.site('https://x.dev', platforms: {ShowcasePlatform.linux}).gitHubDownloads, isNull);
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
        _app('x', const [DownloadListing.site('https://x.dev', platforms: {})]),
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
}
