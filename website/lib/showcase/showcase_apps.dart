/// The apps on the `/showcase` page and the two orders it shows them in.
///
/// Plain Dart, no Jaspr, like `maintainers.dart`, so `dart test` checks the
/// list. The page is pre-rendered in the downloads order; its platform
/// filter and name order run in the browser (`ShowcaseBrowser`).
library;

/// A platform an app runs on, in the order the page shows them.
enum ShowcasePlatform {
  android('Android'),
  ios('iOS'),
  web('Web'),
  macos('macOS'),
  windows('Windows'),
  linux('Linux');

  const ShowcasePlatform(this.label);

  final String label;
}

class ShowcaseApp {
  const ShowcaseApp({
    required this.name,
    required this.icon,
    required this.listings,
  });

  final String name;

  /// An icon served from `web/`: `/images/showcase/<id>-<n>.png`, where
  /// `<id>` is the Google Play application id, `id<trackId>` from the App
  /// Store link for an app only there, or another id of the app's own
  /// listing (a Microsoft Store product id, `<owner>.<repo>` of its GitHub
  /// releases, its web host). Images are cached for a year (firebase.json),
  /// so a new icon takes the next `<n>` instead of overwriting the file.
  final String icon;

  /// Where to get the app, at least one ([checkShowcaseApps]).
  final List<ShowcaseListing> listings;

  /// The platforms of [listings], in [ShowcasePlatform] order. Never written
  /// by hand.
  List<ShowcasePlatform> get platforms => [
    for (final platform in ShowcasePlatform.values)
      if (listings.any((l) => l.platforms.contains(platform))) platform,
  ];

  GooglePlayListing? get googlePlay => _first<GooglePlayListing>();

  AppStoreListing? get appStore => _first<AppStoreListing>();

  /// The first GitHub Releases page among [listings], if any.
  GitHubReleasesListing? get gitHubReleases => _first<GitHubReleasesListing>();

  T? _first<T extends ShowcaseListing>() {
    for (final l in listings) {
      if (l is T) return l;
    }
    return null;
  }
}

/// One place to get an app.
sealed class ShowcaseListing {
  const ShowcaseListing();

  String get url;

  Set<ShowcasePlatform> get platforms;
}

class GooglePlayListing extends ShowcaseListing {
  const GooglePlayListing(this.applicationId, {required this.installs});

  final String applicationId;

  /// The lower bound Google Play shows for the install count: `10K+` is
  /// 10000.
  final int installs;

  @override
  String get url => 'https://play.google.com/store/apps/details?id=$applicationId';

  @override
  Set<ShowcasePlatform> get platforms => const {ShowcasePlatform.android};

  /// The install count as Google Play shows it, e.g. `10K+`.
  String get installsLabel => switch (installs) {
    >= 1000000000 => '${installs ~/ 1000000000}B+',
    >= 1000000 => '${installs ~/ 1000000}M+',
    >= 1000 => '${installs ~/ 1000}K+',
    _ => '$installs+',
  };
}

/// The App Store, for iPhone and iPad, for the Mac, or both.
class AppStoreListing extends ShowcaseListing {
  const AppStoreListing(
    this.url, {
    this.ratings,
    this.platforms = const {ShowcasePlatform.ios},
  });

  @override
  final String url;

  /// `userRatingCount` from the iTunes Lookup API. Apple publishes no download
  /// count, so this orders the apps that are not on Google Play, and such an
  /// app needs it: [byDownloads] throws without it, which fails the build.
  final int? ratings;

  /// [ShowcasePlatform.ios], [ShowcasePlatform.macos] or both.
  @override
  final Set<ShowcasePlatform> platforms;

  /// A listing for the Mac alone takes the Mac App Store badge.
  bool get macOnly => !platforms.contains(ShowcasePlatform.ios);
}

class MicrosoftStoreListing extends ShowcaseListing {
  const MicrosoftStoreListing(this.productId);

  /// The product id in the store's link, e.g. `9WZDNCRFJ3TJ`.
  final String productId;

  @override
  String get url => 'https://apps.microsoft.com/detail/$productId';

  @override
  Set<ShowcasePlatform> get platforms => const {ShowcasePlatform.windows};
}

/// An app that runs in the browser, at [url].
class WebAppListing extends ShowcaseListing {
  const WebAppListing(this.url);

  @override
  final String url;

  @override
  Set<ShowcasePlatform> get platforms => const {ShowcasePlatform.web};
}

/// A page to download the app from: GitHub Releases or the author's site.
sealed class DownloadListing extends ShowcaseListing {
  const DownloadListing({required this.platforms});

  /// The platforms the downloads are built for.
  @override
  final Set<ShowcasePlatform> platforms;
}

/// `https://github.com/<owner>/<repo>/releases`.
class GitHubReleasesListing extends DownloadListing {
  const GitHubReleasesListing(this.owner, this.repo, {required super.platforms, required this.downloads});

  final String owner;

  final String repo;

  /// The sum of `download_count` over every asset of every release, from the
  /// GitHub API, read on the date in [showcaseApps]'s comment.
  final int downloads;

  @override
  String get url => 'https://github.com/$owner/$repo/releases';
}

/// A download page on the author's own site, which publishes no count.
class DownloadSiteListing extends DownloadListing {
  const DownloadSiteListing(this.url, {required super.platforms});

  @override
  final String url;
}

/// Store figures as of 2026-11-07; Shots Studio, Fluwix, Focusara, uniun and
/// 토모토모 as of 2026-12-22. GitHub Releases downloads as of 2026-12-22.
const showcaseApps = <ShowcaseApp>[
  ShowcaseApp(
    name: 'LocalMind: Ollama & LM Studio',
    icon: '/images/showcase/pro.momin.localmind-1.png',
    listings: [
      GooglePlayListing('pro.momin.localmind', installs: 10000),
      AppStoreListing(
        'https://apps.apple.com/us/app/localmind-ollama-lm-studio/id6777025480',
      ),
    ],
  ),
  ShowcaseApp(
    name: 'Homiletics',
    icon: '/images/showcase/com.thirteenone.homiletics-1.png',
    listings: [
      GooglePlayListing('com.thirteenone.homiletics', installs: 5000),
      AppStoreListing('https://apps.apple.com/us/app/homiletics/id1591978405'),
    ],
  ),
  ShowcaseApp(
    name: 'flipper',
    icon: '/images/showcase/rw.flipper-1.png',
    listings: [GooglePlayListing('rw.flipper', installs: 500)],
  ),
  ShowcaseApp(
    name: 'Live Captions XR',
    icon: '/images/showcase/com.livecaptionsxr.app-1.png',
    listings: [GooglePlayListing('com.livecaptionsxr.app', installs: 100)],
  ),
  ShowcaseApp(
    name: 'GiGi by IntelliGeeks',
    icon: '/images/showcase/com.intelligeeks.gigi-1.png',
    listings: [GooglePlayListing('com.intelligeeks.gigi', installs: 10)],
  ),
  ShowcaseApp(
    name: 'Aura - AI 관상·손금',
    icon: '/images/showcase/kr.co.taoist.gwansang-1.png',
    listings: [GooglePlayListing('kr.co.taoist.gwansang', installs: 100)],
  ),
  ShowcaseApp(
    name: 'Clean Expense: Budget Tracker',
    icon: '/images/showcase/com.sutechs.expense-1.png',
    listings: [
      GooglePlayListing('com.sutechs.expense', installs: 100),
      AppStoreListing(
        'https://apps.apple.com/us/app/clean-expense-budget-tracker/id6757723320',
      ),
    ],
  ),
  ShowcaseApp(
    name: 'PortRai',
    icon: '/images/showcase/com.mayandro.portrai-1.png',
    listings: [GooglePlayListing('com.mayandro.portrai', installs: 10)],
  ),
  ShowcaseApp(
    name: '스타팅블록',
    icon: '/images/showcase/com.synapse.startingblock-1.png',
    listings: [
      GooglePlayListing('com.synapse.startingblock', installs: 10),
      AppStoreListing('https://apps.apple.com/kr/app/id6503169644'),
    ],
  ),
  ShowcaseApp(
    name: 'OffRoad: Offline AI',
    icon: '/images/showcase/com.odibillz.offroad-1.png',
    listings: [
      GooglePlayListing('com.odibillz.offroad', installs: 5),
      AppStoreListing(
        'https://apps.apple.com/us/app/offroad-offline-ai/id6778114511',
      ),
    ],
  ),
  ShowcaseApp(
    name: 'Shots Studio',
    icon: '/images/showcase/com.ansah.shots_studio-1.png',
    listings: [GooglePlayListing('com.ansah.shots_studio', installs: 5000)],
  ),
  ShowcaseApp(
    name: 'Fluwix: Flutter Showcases',
    icon: '/images/showcase/com.fluwix-1.png',
    listings: [GooglePlayListing('com.fluwix', installs: 100)],
  ),
  ShowcaseApp(
    name: 'Focusara: Focus Timer & Habits',
    icon: '/images/showcase/com.techoship.focusara-1.png',
    listings: [GooglePlayListing('com.techoship.focusara', installs: 50)],
  ),
  ShowcaseApp(
    name: 'uniun',
    icon: '/images/showcase/in.uniun.app-1.png',
    listings: [
      GooglePlayListing('in.uniun.app', installs: 10),
      AppStoreListing('https://apps.apple.com/us/app/uniun/id6778077321'),
    ],
  ),
  ShowcaseApp(
    name: '토모토모 - AI 친구와 외국어 회화',
    icon: '/images/showcase/id6744299492-1.png',
    listings: [
      AppStoreListing('https://apps.apple.com/kr/app/id6744299492', ratings: 2),
    ],
  ),
  ShowcaseApp(
    name: 'bixAI',
    icon: '/images/showcase/bixat.bixai-1.png',
    listings: [
      GitHubReleasesListing(
        'bixat',
        'BixAI',
        platforms: {ShowcasePlatform.macos, ShowcasePlatform.windows, ShowcasePlatform.linux},
        downloads: 18,
      ),
    ],
  ),
  ShowcaseApp(
    name: 'Octodo',
    icon: '/images/showcase/9PJ4NR9XL3ZQ-1.png',
    listings: [
      MicrosoftStoreListing('9PJ4NR9XL3ZQ'),
      GitHubReleasesListing(
        'invented-pro',
        'octodo',
        platforms: {ShowcasePlatform.macos, ShowcasePlatform.windows, ShowcasePlatform.linux},
        downloads: 1171,
      ),
    ],
  ),
  ShowcaseApp(
    name: 'Spendrix',
    icon: '/images/showcase/spendrix.web.app-1.png',
    listings: [
      WebAppListing('https://spendrix.web.app/app/'),
      GitHubReleasesListing(
        'kafle1',
        'spendrix',
        platforms: {
          ShowcasePlatform.android,
          ShowcasePlatform.ios,
          ShowcasePlatform.macos,
          ShowcasePlatform.windows,
          ShowcasePlatform.linux,
        },
        downloads: 324,
      ),
    ],
  ),
  ShowcaseApp(
    name: 'PokiTavern',
    icon: '/images/showcase/poki.omate.net-1.png',
    listings: [
      DownloadSiteListing('https://poki.omate.net/#download', platforms: {ShowcasePlatform.android}),
    ],
  ),
  ShowcaseApp(
    name: 'GemMate',
    icon: '/images/showcase/linyeping.gemmate-1.png',
    listings: [
      GitHubReleasesListing('linyeping', 'GemMate', platforms: {ShowcasePlatform.android}, downloads: 1965),
    ],
  ),
  ShowcaseApp(
    name: 'KapyNotes',
    icon: '/images/showcase/kapybara-org.kapynotes-app-1.png',
    listings: [
      GitHubReleasesListing(
        'kapybara-org',
        'kapynotes-app',
        platforms: {ShowcasePlatform.macos, ShowcasePlatform.windows, ShowcasePlatform.linux},
        downloads: 1544,
      ),
    ],
  ),
  ShowcaseApp(
    name: 'pckt',
    icon: '/images/showcase/pritam-ravani.pckt-1.png',
    listings: [
      GitHubReleasesListing('pritam-ravani', 'pckt', platforms: {ShowcasePlatform.android}, downloads: 377),
    ],
  ),
  ShowcaseApp(
    name: 'Holt',
    icon: '/images/showcase/cedar-panda.holt-1.png',
    listings: [
      GitHubReleasesListing('cedar-panda', 'Holt', platforms: {ShowcasePlatform.android}, downloads: 330),
    ],
  ),
  ShowcaseApp(
    name: 'wakaranai',
    icon: '/images/showcase/sayuri128.wakaranai-1.png',
    listings: [
      GitHubReleasesListing('Sayuri128', 'wakaranai', platforms: {ShowcasePlatform.android}, downloads: 249),
    ],
  ),
  ShowcaseApp(
    name: 'Kotobashu',
    icon: '/images/showcase/finestcrtn.kotobashu-1.png',
    // Its desktop builds run no model on the device; only Android's does.
    listings: [
      GitHubReleasesListing('finestcrtn', 'kotobashu', platforms: {ShowcasePlatform.android}, downloads: 131),
    ],
  ),
  ShowcaseApp(
    name: 'Nova Assistant',
    icon: '/images/showcase/involvex.nova-assistant-1.png',
    listings: [
      GitHubReleasesListing('involvex', 'nova-assistant', platforms: {ShowcasePlatform.android}, downloads: 103),
    ],
  ),
];

/// By name, ignoring case.
int compareByName(ShowcaseApp a, ShowcaseApp b) => a.name.toLowerCase().compareTo(b.name.toLowerCase());

/// The figure an app is ordered by: the first of its Google Play installs,
/// its App Store ratings and its GitHub Releases downloads, or none.
///
/// The tier keeps the three apart: installs, ratings and downloads are not
/// the same count, so apps on Google Play come first, then apps only on the
/// App Store, then apps only on GitHub Releases, then the rest.
({int tier, int count}) _popularity(ShowcaseApp app) {
  if (app.googlePlay case final play?) return (tier: 0, count: play.installs);
  if (app.appStore case final store?) {
    return (
      tier: 1,
      count:
          store.ratings ??
          (throw StateError(
            '${app.name} is on the App Store, not Google Play, and needs its ratings',
          )),
    );
  }
  if (app.gitHubReleases case final releases?) return (tier: 2, count: releases.downloads);
  return (tier: 3, count: 0);
}

/// Most popular first, by [_popularity]; apps with no figure come last. Ties,
/// and the apps with no figure, go by name.
int compareByDownloads(ShowcaseApp a, ShowcaseApp b) {
  final x = _popularity(a);
  final y = _popularity(b);
  final byFigure = x.tier != y.tier ? x.tier.compareTo(y.tier) : y.count.compareTo(x.count);
  return byFigure != 0 ? byFigure : compareByName(a, b);
}

/// Throws [StateError], which fails the build, for an app without a listing,
/// a listing without a platform or an https link, an App Store listing on
/// another platform than iOS or macOS, a GitHub repository that cannot be
/// one, a download site on GitHub (its releases are a
/// [GitHubReleasesListing], counted), or an app that lacks the figure it is
/// ordered by.
///
/// The comparison reads an app's figure only when it meets another app, so
/// a single app without it would otherwise pass.
void checkShowcaseApps(List<ShowcaseApp> apps) {
  for (final app in apps) {
    if (app.listings.isEmpty) throw StateError('${app.name} has no listing');
    for (final listing in app.listings) {
      if (listing.platforms.isEmpty) throw StateError('${app.name}: ${listing.url} names no platform');
      final url = Uri.tryParse(listing.url);
      if (url == null || url.scheme != 'https' || url.host.isEmpty) {
        throw StateError('${app.name}: ${listing.url} is not an https link');
      }
      switch (listing) {
        case GitHubReleasesListing(:final owner, :final repo)
            when !_gitHubOwner.hasMatch(owner) || !_isGitHubRepo(repo):
          throw StateError('${app.name}: $owner/$repo is not a GitHub repository');
        case DownloadSiteListing() when url.host == 'github.com' || url.host == 'www.github.com':
          throw StateError('${app.name}: ${listing.url} is on GitHub: list its releases as a GitHubReleasesListing');
        default:
      }
      if (listing is AppStoreListing &&
          !listing.platforms.every(
            (p) => p == ShowcasePlatform.ios || p == ShowcasePlatform.macos,
          )) {
        throw StateError('${app.name}: the App Store is for iOS and macOS');
      }
    }
    _popularity(app);
  }
}

/// [apps] in the order of [compareByDownloads], after [checkShowcaseApps].
List<ShowcaseApp> byDownloads(List<ShowcaseApp> apps) {
  checkShowcaseApps(apps);
  return [...apps]..sort(compareByDownloads);
}

/// [apps] in the order of [compareByName].
List<ShowcaseApp> byName(List<ShowcaseApp> apps) => [...apps]..sort(compareByName);

/// The submission function's rules for a GitHub owner and repository
/// (`website/functions/lib/src/submission.dart`, its `_owner`, `_repo` and
/// `_isRepo`; `test/github_rules_test.dart` keeps the expressions equal):
/// an owner does not start or end with `-`, and a repository is not `.` or
/// `..` and does not end in `.git`.
final _gitHubOwner = RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$');
final _gitHubRepo = RegExp(r'^[A-Za-z0-9._-]{1,100}$');

bool _isGitHubRepo(String name) => _gitHubRepo.hasMatch(name) && name != '.' && name != '..' && !name.endsWith('.git');
