import 'package:jaspr/dom.dart';
import 'package:jaspr/jaspr.dart';

import '../theme/brand.dart';
import 'showcase_apps.dart';

/// A choice in one of the page's controls.
abstract interface class ShowcaseOption {
  String get label;
}

/// Which platform's apps the grid shows.
class ShowcasePlatformFilter implements ShowcaseOption {
  const ShowcasePlatformFilter._(this.platform);

  /// Every app.
  static const all = ShowcasePlatformFilter._(null);

  /// [all], then one per [ShowcasePlatform].
  static final values = [all, for (final p in ShowcasePlatform.values) ShowcasePlatformFilter._(p)];

  /// Null for [all].
  final ShowcasePlatform? platform;

  @override
  String get label => platform?.label ?? 'All';

  bool shows(ShowcaseApp app) => platform == null || app.platforms.contains(platform);

  @override
  bool operator ==(Object other) => other is ShowcasePlatformFilter && other.platform == platform;

  @override
  int get hashCode => platform.hashCode;
}

/// The order of the grid.
enum ShowcaseSort implements ShowcaseOption {
  downloads('Downloads'),
  name('Name');

  const ShowcaseSort(this.label);

  @override
  final String label;

  List<ShowcaseApp> apply(List<ShowcaseApp> apps) => switch (this) {
    downloads => byDownloads(apps),
    name => byName(apps),
  };
}

/// The platform filter, the sort order and the grid of [showcaseApps].
///
/// A `@client` component: the page is prerendered with every app by
/// downloads, and the controls re-render the grid in the browser. There is
/// one grid, so the order on screen is also the order of Tab and of a screen
/// reader.
///
/// The store badges are the stores' own artwork, unmodified, under their
/// guidelines: 40px high (Apple's onscreen minimum; Google's and
/// Microsoft's badges are the same height, as Google's guidelines ask), a
/// quarter of that as clear space and Apple's black badges first. A web app
/// and a download page have no store and get a plain button. The trademark
/// lines are on the page, below.
@client
class ShowcaseBrowser extends StatefulComponent {
  const ShowcaseBrowser({super.key});

  @override
  State<ShowcaseBrowser> createState() => ShowcaseBrowserState();
}

class ShowcaseBrowserState extends State<ShowcaseBrowser> {
  ShowcasePlatformFilter _platform = ShowcasePlatformFilter.all;
  ShowcaseSort _sort = ShowcaseSort.downloads;

  static const _external = {'target': '_blank', 'rel': 'noopener'};

  @override
  Component build(BuildContext context) {
    final apps = _sort.apply(showcaseApps).where(_platform.shows).toList();
    return div(classes: 'sc-browser', [
      div(classes: 'sc-controls', [
        _control(
          'sc-platform-caption',
          'Platform',
          ShowcasePlatformFilter.values,
          _platform,
          (value) => _platform = value,
        ),
        _control('sc-sort-caption', 'Sort by', ShowcaseSort.values, _sort, (value) => _sort = value),
      ]),
      // Read out when a filter changes the grid, which a screen reader does
      // not otherwise notice.
      p(
        classes: 'sc-count',
        attributes: {'aria-live': 'polite'},
        [
          Component.text('${apps.length} ${apps.length == 1 ? 'app' : 'apps'}'),
        ],
      ),
      div(classes: 'sc-grid', [
        for (var i = 0; i < apps.length; i++) _appCard(apps[i], 'sc-app-$i'),
        _yourAppCard(),
      ]),
    ]);
  }

  /// A labelled group of toggle buttons; the pressed one is the current value.
  Component _control<T extends ShowcaseOption>(
    String captionId,
    String caption,
    List<T> options,
    T current,
    void Function(T) select,
  ) {
    return div(
      classes: 'sc-control',
      attributes: {'role': 'group', 'aria-labelledby': captionId},
      [
        span(id: captionId, classes: 'sc-control-caption', [Component.text(caption)]),
        for (final o in options)
          button(
            type: ButtonType.button,
            classes: 'sc-option',
            attributes: {'aria-pressed': '${o == current}'},
            onClick: () => setState(() => select(o)),
            [Component.text(o.label)],
          ),
      ],
    );
  }

  /// The icon's alt is empty because the name beside it already names it. The
  /// glow behind it is the same icon, blurred, so it takes the icon's colours.
  /// Every badge link describes itself with the app's name: their own names
  /// repeat from card to card.
  ///
  /// Keyed by the app's name, so a new filter or order moves a card instead
  /// of reusing it for another app (and reloading its icon).
  static Component _appCard(ShowcaseApp app, String nameId) {
    final describedByName = {..._external, 'aria-describedby': nameId};
    return article(key: ValueKey(app.name), classes: 'sc-card', [
      div(
        classes: 'sc-icon-wrap',
        styles: Styles(raw: {'--sc-icon': 'url("${app.icon}")'}),
        [
          img(
            src: app.icon,
            alt: '',
            classes: 'sc-icon',
            attributes: const {'width': '64', 'height': '64', 'loading': 'lazy'},
          ),
        ],
      ),
      div(classes: 'sc-head-row', [
        h2(id: nameId, classes: 'sc-name', [Component.text(app.name)]),
        _platforms(app.platforms),
      ]),
      div(classes: 'sc-badges', [
        for (final listing in _inBadgeOrder(app.listings)) _listing(listing, describedByName),
      ]),
    ]);
  }

  /// Apple's guidelines put the App Store badge first in a lineup; the other
  /// stores follow, then the plain buttons.
  static List<ShowcaseListing> _inBadgeOrder(List<ShowcaseListing> listings) {
    int rank(ShowcaseListing l) => switch (l) {
      AppStoreListing(macOnly: false) => 0,
      AppStoreListing() => 1,
      GooglePlayListing() => 2,
      MicrosoftStoreListing() => 3,
      WebAppListing() => 4,
      DownloadListing() => 5,
    };
    return [...listings]..sort((x, y) => rank(x).compareTo(rank(y)));
  }

  static Component _listing(ShowcaseListing listing, Map<String, String> attributes) {
    Component badge(String src, String alt, String cls, int width) => a(
      href: listing.url,
      classes: 'sc-badge',
      attributes: attributes,
      [
        img(src: src, alt: alt, classes: cls, attributes: {'width': '$width', 'height': '40'}),
      ],
    );
    return switch (listing) {
      AppStoreListing(macOnly: false) => badge(
        '/images/showcase/badges/app-store-black.svg',
        'Download on the App Store',
        'sc-badge-apple',
        120,
      ),
      AppStoreListing() => badge(
        '/images/showcase/badges/mac-app-store-black.svg',
        'Download on the Mac App Store',
        'sc-badge-mac',
        156,
      ),
      GooglePlayListing(:final installsLabel) => div(classes: 'sc-badge-group', [
        badge('/images/showcase/badges/google-play.png', 'Get it on Google Play', 'sc-badge-play', 134),
        span(classes: 'sc-downloads', [Component.text('$installsLabel downloads')]),
      ]),
      MicrosoftStoreListing() => badge(
        '/images/showcase/badges/microsoft-store-dark.svg',
        'Get it from Microsoft',
        'sc-badge-microsoft',
        146,
      ),
      WebAppListing() => a(href: listing.url, classes: 'sc-button', attributes: attributes, [Component.text('Open')]),
      GitHubReleasesListing(:final downloads) => div(classes: 'sc-badge-group', [
        a(href: listing.url, classes: 'sc-button', attributes: attributes, [Component.text('Download')]),
        span(classes: 'sc-downloads', [Component.text('${_count(downloads)} GitHub downloads')]),
      ]),
      DownloadSiteListing() => a(
        href: listing.url,
        classes: 'sc-button',
        attributes: attributes,
        [Component.text('Download')],
      ),
    };
  }

  /// `1234` as `1,234`.
  static String _count(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

  /// The app's platforms as small icons, each named for a screen reader and
  /// on hover. The icons are plain device shapes, not the platforms' logos,
  /// whose owners restrict their use; the name tells Android from iOS.
  static Component _platforms(List<ShowcasePlatform> platforms) {
    return ul(
      classes: 'sc-platforms',
      attributes: {'aria-label': 'Platforms'},
      [
        for (final platform in platforms)
          li(
            classes: 'sc-platform',
            attributes: {'title': platform.label},
            [
              svg(
                viewBox: '0 0 24 24',
                width: 14.px,
                height: 14.px,
                attributes: const {'aria-hidden': 'true'},
                [
                  path(
                    d: _glyph(platform),
                    stroke: Brand.white70,
                    strokeWidth: '1.8',
                    attributes: const {'fill': 'none', 'stroke-linecap': 'round', 'stroke-linejoin': 'round'},
                    [],
                  ),
                ],
              ),
              span(classes: 'sc-platform-name', [Component.text(platform.label)]),
            ],
          ),
      ],
    );
  }

  static String _glyph(ShowcasePlatform platform) => switch (platform) {
    // A phone.
    ShowcasePlatform.android ||
    ShowcasePlatform.ios => 'M8 3h8a1 1 0 0 1 1 1v16a1 1 0 0 1-1 1H8a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1zM11 18h2',
    // A globe.
    ShowcasePlatform.web =>
      'M12 3a9 9 0 1 0 0 18a9 9 0 1 0 0-18zM3 12h18M12 3c2.5 2.6 3.8 5.6 3.8 9s-1.3 6.4-3.8 9c-2.5-2.6-3.8-5.6-3.8-9s1.3-6.4 3.8-9z',
    // A laptop.
    ShowcasePlatform.macos => 'M5 5h14v10H5zM3 18h18',
    // A monitor on a stand.
    ShowcasePlatform.windows || ShowcasePlatform.linux => 'M3 4h18v12H3zM9 20h6M12 16v4',
  };

  /// Last under every filter and order; it leads to the submission form.
  static Component _yourAppCard() {
    return a(href: '/showcase/submit', classes: 'sc-card sc-yours', [
      div(classes: 'sc-yours-plus', [
        svg(
          viewBox: '0 0 24 24',
          width: 24.px,
          height: 24.px,
          attributes: const {'aria-hidden': 'true'},
          [
            path(
              d: 'M12 5v14M5 12h14',
              stroke: Brand.blueLight,
              strokeWidth: '2.2',
              attributes: const {'stroke-linecap': 'round'},
              [],
            ),
          ],
        ),
      ]),
      p(classes: 'sc-yours-text', [Component.text('Your app here')]),
    ]);
  }

  @css
  static List<StyleRule> get styles => [
    css('.sc-browser').styles(
      display: Display.flex,
      flexDirection: FlexDirection.column,
      gap: Gap.all(1.25.rem),
    ),

    // ---- filter and sort ----
    css('.sc-controls').styles(
      display: Display.flex,
      flexDirection: FlexDirection.row,
      flexWrap: FlexWrap.wrap,
      gap: Gap(row: 0.75.rem, column: 2.rem),
    ),
    css('.sc-control').styles(
      display: Display.flex,
      flexDirection: FlexDirection.row,
      flexWrap: FlexWrap.wrap,
      alignItems: AlignItems.center,
      gap: Gap.all(0.45.rem),
    ),
    css('.sc-control-caption').styles(
      margin: Margin.only(right: 0.25.rem),
      color: Brand.white50,
      fontFamily: Brand.fontSans,
      fontSize: 0.85.rem,
    ),
    css('.sc-count').styles(
      margin: Margin.only(top: 1.rem),
      color: Brand.white50,
      fontFamily: Brand.fontSans,
      fontSize: 0.85.rem,
    ),
    css('.sc-option').styles(
      padding: Padding.symmetric(horizontal: 0.85.rem, vertical: 0.4.rem),
      border: Border.all(color: Color('rgba(255,255,255,0.15)'), width: 1.px),
      radius: BorderRadius.circular(999.px),
      cursor: Cursor.pointer,
      color: Brand.white70,
      fontFamily: Brand.fontSans,
      fontSize: 0.9.rem,
      fontWeight: FontWeight.w500,
      backgroundColor: Color('transparent'),
    ),
    css('.sc-option:hover').styles(color: Brand.white),
    css('.sc-option[aria-pressed="true"]').styles(
      border: Border.all(color: Brand.blue, width: 1.px),
      color: Brand.white,
      fontWeight: FontWeight.w700,
      backgroundColor: Color('rgba(59,130,246,0.22)'),
    ),
    css('.sc-option:focus-visible').styles(
      raw: {
        'outline': '2px solid ${Brand.blueLight.value}',
        'outline-offset': '2px',
      },
    ),

    // ---- cards ----
    // A row per app, as in a store's list: the icon on the left, the name
    // and the badges beside it. Two columns from a 1080px viewport, where a
    // card has room for both badges and the download count on one line, one
    // below; `min(…, 100%)` keeps a 320px screen from scrolling sideways.
    css('.sc-grid').styles(
      display: Display.grid,
      gap: Gap.all(1.rem),
      raw: {'grid-template-columns': 'repeat(auto-fill, minmax(min(500px, 100%), 1fr))'},
    ),
    css('.sc-card').styles(
      display: Display.grid,
      padding: Padding.symmetric(horizontal: 1.25.rem, vertical: 1.1.rem),
      border: Border.all(color: Color('rgba(255,255,255,0.08)'), width: 1.px),
      radius: BorderRadius.circular(14.px),
      alignItems: AlignItems.center,
      backgroundColor: Color('rgba(255,255,255,0.035)'),
      raw: {
        'grid-template-columns': '64px minmax(0, 1fr)',
        'column-gap': '1rem',
        'row-gap': '0.75rem',
        'align-content': 'center',
      },
    ),
    css('.sc-icon-wrap').styles(
      position: Position.relative(),
      width: 64.px,
      height: 64.px,
      raw: {'grid-row': 'span 2'},
    ),
    css('.sc-icon-wrap::before').styles(
      content: '',
      position: Position.absolute(top: 6.px, left: 6.px, right: 6.px, bottom: 6.px),
      radius: BorderRadius.circular(16.px),
      opacity: 0.5,
      raw: {
        'background': 'var(--sc-icon) center / cover',
        'filter': 'blur(18px)',
      },
    ),
    // Scoped under `.landing-root`: its `img { height: auto }` reset is
    // (0,1,1) and would beat a bare `.sc-icon` (0,1,0) — see
    // `.landing-root .navbar-logo` in nav_bar.dart.
    css('.landing-root .sc-icon').styles(
      display: Display.block,
      position: Position.relative(),
      width: 100.percent,
      height: 100.percent,
      radius: BorderRadius.circular(14.px),
      raw: {'object-fit': 'cover'},
    ),
    // Scoped for the same reason: `.landing-root h2 { margin: 0 }` is
    // (0,1,1).
    css('.landing-root .sc-name').styles(
      margin: Margin.zero,
      color: Brand.white,
      fontFamily: Brand.fontSans,
      fontSize: 1.rem,
      fontWeight: FontWeight.w600,
      lineHeight: 1.35.em,
    ),
    // The gaps are the badges' clear space: a quarter of their 40px height.
    css('.sc-badges').styles(
      display: Display.flex,
      flexDirection: FlexDirection.row,
      flexWrap: FlexWrap.wrap,
      alignItems: AlignItems.center,
      gap: Gap.all(10.px),
      raw: {'align-self': 'start'},
    ),
    css('.sc-badge').styles(display: Display.block, raw: {'line-height': '0'}),
    css('.landing-root .sc-badge-apple').styles(display: Display.block, width: 120.px, height: 40.px),
    css('.landing-root .sc-badge-mac').styles(display: Display.block, width: 156.px, height: 40.px),
    css('.landing-root .sc-badge-play').styles(display: Display.block, width: 134.px, height: 40.px),
    css('.landing-root .sc-badge-microsoft').styles(display: Display.block, width: 146.px, height: 40.px),
    // As high as a badge, so a row of badges and buttons lines up.
    css('.sc-button').styles(
      display: Display.inlineFlex,
      height: 40.px,
      padding: Padding.symmetric(horizontal: 1.1.rem),
      border: Border.all(color: Color('rgba(255,255,255,0.35)'), width: 1.px),
      radius: BorderRadius.circular(8.px),
      boxSizing: BoxSizing.borderBox,
      alignItems: AlignItems.center,
      color: Brand.white,
      textDecoration: TextDecoration.none,
      fontFamily: Brand.fontSans,
      fontSize: 0.95.rem,
      fontWeight: FontWeight.w600,
      backgroundColor: Color('#000'),
    ),
    css('.sc-button:hover').styles(
      border: Border.all(color: Brand.blueLight, width: 1.px),
    ),
    css('.sc-button:focus-visible').styles(
      raw: {'outline': '2px solid ${Brand.blueLight.value}', 'outline-offset': '2px'},
    ),
    css('.sc-head-row').styles(
      display: Display.flex,
      flexDirection: FlexDirection.column,
      gap: Gap.all(0.35.rem),
      raw: {'align-self': 'end'},
    ),
    // Scoped under `.landing-root` for its `ul`/`li` resets.
    css('.landing-root .sc-platforms').styles(
      display: Display.flex,
      padding: Padding.zero,
      margin: Margin.zero,
      flexDirection: FlexDirection.row,
      flexWrap: FlexWrap.wrap,
      gap: Gap(row: 0.3.rem, column: 0.7.rem),
      raw: {'list-style': 'none'},
    ),
    css('.landing-root .sc-platform').styles(
      display: Display.inlineFlex,
      alignItems: AlignItems.center,
      gap: Gap.all(0.25.rem),
      color: Brand.white50,
      fontFamily: Brand.fontSans,
      fontSize: 0.75.rem,
      lineHeight: 1.em,
    ),
    css('.sc-badge-group').styles(
      display: Display.flex,
      flexDirection: FlexDirection.row,
      alignItems: AlignItems.center,
      gap: Gap.all(10.px),
    ),
    css('.sc-downloads').styles(
      color: Brand.white50,
      fontFamily: Brand.fontSans,
      fontSize: 0.78.rem,
      lineHeight: 1.em,
      raw: {'white-space': 'nowrap'},
    ),

    // ---- "Your app here" ----
    css('.sc-yours').styles(
      border: Border.all(color: Color('rgba(147,197,253,0.4)'), width: 1.5.px, style: BorderStyle.dashed),
      textDecoration: TextDecoration.none,
      backgroundColor: Color('transparent'),
    ),
    css('.sc-yours:hover').styles(
      border: Border.all(color: Brand.blueLight, width: 1.5.px, style: BorderStyle.dashed),
      backgroundColor: Color('rgba(147,197,253,0.06)'),
    ),
    css('.sc-yours:focus-visible').styles(
      raw: {'outline': '2px solid ${Brand.blueLight.value}', 'outline-offset': '2px'},
    ),
    css('.sc-yours-plus').styles(
      display: Display.flex,
      width: 64.px,
      height: 64.px,
      border: Border.all(color: Color('rgba(147,197,253,0.4)'), width: 1.5.px, style: BorderStyle.dashed),
      radius: BorderRadius.circular(14.px),
      justifyContent: JustifyContent.center,
      alignItems: AlignItems.center,
    ),
    css('.landing-root .sc-yours-text').styles(
      margin: Margin.zero,
      color: Brand.white70,
      fontFamily: Brand.fontSans,
      fontSize: 1.rem,
      fontWeight: FontWeight.w600,
    ),

    // ---- narrow screens ----
    StyleRule.media(
      query: MediaQuery.screen(maxWidth: 640.px),
      styles: [
        // A narrow card: the icon beside the name only, the badges below
        // both, and the download count under the Google Play badge.
        css('.sc-card').styles(
          padding: Padding.all(1.rem),
          raw: {'grid-template-columns': '48px minmax(0, 1fr)', 'column-gap': '0.85rem'},
        ),
        css('.sc-icon-wrap').styles(width: 48.px, height: 48.px, raw: {'grid-row': 'auto'}),
        css('.landing-root .sc-icon').styles(radius: BorderRadius.circular(11.px)),
        css('.sc-head-row').styles(raw: {'align-self': 'center'}),
        css('.sc-badges').styles(alignItems: AlignItems.start, raw: {'grid-column': '1 / -1'}),
        css('.sc-badge-group').styles(flexDirection: FlexDirection.column, alignItems: AlignItems.start),
        css('.sc-yours-plus').styles(width: 48.px, height: 48.px),
      ],
    ),
  ];
}
