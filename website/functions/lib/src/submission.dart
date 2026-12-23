/// A request to list an app on flutteredge.ai/showcase, as the site's form
/// sends it, checked field by field.
library;

/// A submission that does not pass the checks. [message] is shown to the
/// person who sent it, so it names the field and says what is wrong.
class SubmissionException implements Exception {
  SubmissionException(this.message);

  final String message;

  @override
  String toString() => 'SubmissionException: $message';
}

/// The packages an app on the showcase can be built with.
const showcasePackages = {'flutter_edge_ai', 'flutter_gemma'};

class Submission {
  Submission._({
    required this.googlePlayId,
    required this.appStoreId,
    required this.appStoreCountry,
    required this.microsoftStoreId,
    required this.webAppUrl,
    required this.download,
    required this.appName,
    required this.packages,
    required this.onDevice,
    required this.email,
    required this.source,
  });

  /// Checks [data], the callable's payload, and throws [SubmissionException]
  /// on the first field that does not pass.
  factory Submission.parse(Object? data) {
    if (data is! Map) throw SubmissionException('The request has no fields.');
    final googlePlayUrl = _optionalString(data, 'googlePlayUrl', maxLength: 300);
    final appStoreUrl = _optionalString(data, 'appStoreUrl', maxLength: 300);
    final microsoftStoreUrl = _optionalString(data, 'microsoftStoreUrl', maxLength: 300);
    final webAppUrl = _optionalString(data, 'webAppUrl', maxLength: 300);
    final downloadUrl = _optionalString(data, 'downloadUrl', maxLength: 300);
    if (googlePlayUrl == null &&
        appStoreUrl == null &&
        microsoftStoreUrl == null &&
        webAppUrl == null &&
        downloadUrl == null) {
      throw SubmissionException(missingLinkMessage);
    }
    final appStore = appStoreUrl == null ? null : parseAppStoreUrl(appStoreUrl);
    final sourceUrl = _optionalString(data, 'sourceUrl', maxLength: 300);
    final packages = data['packages'];
    if (packages is! List || packages.isEmpty || !packages.every(showcasePackages.contains)) {
      throw SubmissionException('Choose flutter_edge_ai, flutter_gemma or both.');
    }
    final onDevice = _optionalString(data, 'onDevice', maxLength: 500, multiline: true);
    if (onDevice == null) throw SubmissionException('Say what the app runs on the device.');
    final email = _optionalString(data, 'email', maxLength: 254);
    if (email == null || !_email.hasMatch(email)) throw SubmissionException('Give an email address to reach you at.');
    if (data['isDeveloper'] != true) throw SubmissionException('Only the app\'s developer or publisher can submit it.');
    if (data['consent'] != true) throw SubmissionException('Agree to show the app on the showcase.');
    final appName = _optionalString(data, 'appName', maxLength: 100);
    // Google Play and the App Store pages name the app; the Microsoft Store
    // page is only checked for a 200, so it names nothing, as a site does.
    if (appName == null && googlePlayUrl == null && appStoreUrl == null) {
      throw SubmissionException(missingNameMessage);
    }
    return Submission._(
      googlePlayId: googlePlayUrl == null ? null : parseGooglePlayUrl(googlePlayUrl),
      appStoreId: appStore?.id,
      appStoreCountry: appStore?.country,
      microsoftStoreId: microsoftStoreUrl == null ? null : parseMicrosoftStoreUrl(microsoftStoreUrl),
      webAppUrl: webAppUrl == null ? null : parseWebAppUrl(webAppUrl),
      download: downloadUrl == null ? null : parseDownloadUrl(downloadUrl),
      appName: appName,
      packages: {for (final p in packages) p as String},
      onDevice: onDevice,
      email: email,
      source: sourceUrl == null ? null : parseGitHubUrl(sourceUrl),
    );
  }

  /// The application id from the Google Play link, e.g. `rw.flipper`.
  final String? googlePlayId;

  /// The numeric id from the App Store link (`id1591978405`).
  final int? appStoreId;

  /// The storefront from the App Store link (`/us/app/…`), if it names one.
  final String? appStoreCountry;

  /// The product id from the Microsoft Store link, upper case, e.g.
  /// `9WZDNCRFJ3TJ`.
  final String? microsoftStoreId;

  /// Where the app runs in the browser. Not checked: reviewed by hand.
  final Uri? webAppUrl;

  /// The download page: GitHub Releases, which are checked, or another site,
  /// which is reviewed by hand.
  final DownloadPage? download;

  /// The name to show instead of the store's, if any.
  final String? appName;

  final Set<String> packages;

  /// What the app runs on the device, in the submitter's words.
  final String onDevice;

  final String email;

  /// The app's public repository, when it is open source.
  final GitHubSource? source;

  /// One document per app, so a second submission of the same app is
  /// refused instead of stored twice. The first link in the form's order
  /// names it: Google Play, the App Store, the Microsoft Store, the web app,
  /// the download page. A site's link is encoded, since a document id has no
  /// `/`.
  String get documentId {
    if (googlePlayId case final id?) return 'play:$id';
    if (appStoreId case final id?) return 'appstore:$id';
    if (microsoftStoreId case final id?) return 'microsoft:$id';
    if (webAppUrl case final url?) return 'web:${Uri.encodeComponent(siteKey(url))}';
    return switch (download!) {
      GitHubReleases(:final owner, :final repo) => 'github:${owner.toLowerCase()}:${repo.toLowerCase()}',
      DownloadSite(:final url) => 'download:${Uri.encodeComponent(siteKey(url))}',
    };
  }

  static final _email = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
}

/// A site's link as one key for the same page however it is typed: the host
/// in lower case and without `www.`, the path without a final `/`, and no
/// scheme, query or fragment.
String siteKey(Uri url) {
  final host = url.host.toLowerCase();
  final path = url.path.endsWith('/') ? url.path.substring(0, url.path.length - 1) : url.path;
  return '${host.startsWith('www.') ? host.substring(4) : host}${url.hasPort ? ':${url.port}' : ''}$path';
}

/// The application id from a Google Play details link, or
/// [SubmissionException].
String parseGooglePlayUrl(String url) {
  final uri = Uri.tryParse(url);
  final id = uri?.queryParameters['id'];
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'play.google.com' ||
      uri.path != '/store/apps/details' ||
      id == null ||
      !_applicationId.hasMatch(id)) {
    throw SubmissionException('The Google Play link should look like https://play.google.com/store/apps/details?id=…');
  }
  return id;
}

/// The id and the storefront from an App Store link, or
/// [SubmissionException].
({int id, String? country}) parseAppStoreUrl(String url) {
  final uri = Uri.tryParse(url);
  final segments = uri?.pathSegments ?? const <String>[];
  final match = segments.isEmpty ? null : _appStoreId.firstMatch(segments.last);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'apps.apple.com' ||
      !segments.contains('app') ||
      match == null) {
    throw SubmissionException('The App Store link should look like https://apps.apple.com/…/app/…/id…');
  }
  final country = segments.first.length == 2 ? segments.first : null;
  return (id: int.parse(match.group(1)!), country: country);
}

/// A public GitHub repository from the form, and the folder of the app in
/// it when the link names one (`…/tree/<ref>/<path>`).
typedef GitHubSource = ({String owner, String repo, String? ref, String? path});

/// The link's repository, or [SubmissionException].
GitHubSource parseGitHubUrl(String url) {
  final uri = Uri.tryParse(url);
  final segments = [...?uri?.pathSegments.where((s) => s.isNotEmpty)];
  // The name is checked after `.git` is cut, which could leave `..`.
  final repo = switch (segments) {
    [_, final name, ...] when name.endsWith('.git') => name.substring(0, name.length - 4),
    [_, final name, ...] => name,
    _ => '',
  };
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'github.com' ||
      segments.length < 2 ||
      !_owner.hasMatch(segments[0]) ||
      !_isRepo(repo) ||
      (segments.length > 2 && (segments[2] != 'tree' || segments.length < 4)) ||
      // The ref and the folder go into raw.githubusercontent.com's path, so
      // a `..` or an encoded `/` in them would read another repository.
      !segments.skip(3).every(_isPathSegment)) {
    throw SubmissionException('The GitHub link should look like https://github.com/<owner>/<repo>');
  }
  return (
    owner: segments[0],
    repo: repo,
    ref: segments.length > 3 ? segments[3] : null,
    path: segments.length > 4 ? segments.sublist(4).join('/') : null,
  );
}

/// The message for a submission without a name and without a link that
/// gives one.
const missingNameMessage = "Give the app's name: only a Google Play or App Store link gives one.";

/// The message for a submission without any link.
const missingLinkMessage =
    'Give at least one link: Google Play, the App Store, the Microsoft Store, a web app or a download page.';

/// The product id from a Microsoft Store link
/// (`https://apps.microsoft.com/detail/<id>`, or the older
/// `…/store/detail/<name>/<id>`), upper case, or [SubmissionException].
String parseMicrosoftStoreUrl(String url) {
  final uri = Uri.tryParse(url);
  final segments = [...?uri?.pathSegments.where((s) => s.isNotEmpty)];
  final id = segments.isEmpty ? null : segments.last.toUpperCase();
  final detail =
      (segments.length == 2 && segments[0] == 'detail') ||
      (segments.length == 4 && segments[0] == 'store' && segments[1] == 'detail');
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host != 'apps.microsoft.com' ||
      !detail ||
      !_microsoftId.hasMatch(id!)) {
    throw SubmissionException('The Microsoft Store link should look like https://apps.microsoft.com/detail/…');
  }
  return id;
}

/// The web app's link, or [SubmissionException]: an https site that is not
/// a store's or GitHub's.
Uri parseWebAppUrl(String url) {
  final uri = parseHttpsUrl(url, 'web app');
  _refuseStoreHost(uri, 'Web app');
  if (_isGitHub(uri)) {
    throw SubmissionException(
      'Web app: a GitHub link goes in the download page field (its releases) or the source code field.',
    );
  }
  return uri;
}

/// A link to a store in a field for a site: [SubmissionException] naming the
/// store's own field.
void _refuseStoreHost(Uri uri, String field) {
  final store = switch (uri.host.toLowerCase()) {
    'play.google.com' => 'Google Play',
    'apps.apple.com' || 'itunes.apple.com' => 'App Store',
    'apps.microsoft.com' => 'Microsoft Store',
    _ => null,
  };
  if (store != null) throw SubmissionException('$field: that is a $store link: put it in the $store field.');
}

bool _isGitHub(Uri uri) => const {'github.com', 'www.github.com'}.contains(uri.host.toLowerCase());

/// An https link to a site, or [SubmissionException] naming [what].
Uri parseHttpsUrl(String url, String what) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    throw SubmissionException('The $what link should be an https:// address.');
  }
  return uri;
}

/// Where the app can be downloaded.
sealed class DownloadPage {
  const DownloadPage(this.url);

  final Uri url;
}

/// `https://github.com/<owner>/<repo>/releases`: checked through the GitHub
/// API.
class GitHubReleases extends DownloadPage {
  GitHubReleases(this.owner, this.repo) : super(Uri.https('github.com', '/$owner/$repo/releases'));

  final String owner;

  final String repo;
}

/// Any other https site: reviewed by hand.
class DownloadSite extends DownloadPage {
  DownloadSite(super.url);
}

/// The download page, or [SubmissionException]. A GitHub link must be the
/// repository's releases page (or a release on it), since the rest of GitHub
/// is not a download page.
DownloadPage parseDownloadUrl(String url) {
  final uri = parseHttpsUrl(url, 'download page');
  _refuseStoreHost(uri, 'Download page');
  if (!_isGitHub(uri)) return DownloadSite(uri);
  final segments = [...uri.pathSegments.where((s) => s.isNotEmpty)];
  if (segments.length < 3 || segments[2] != 'releases' || !_owner.hasMatch(segments[0]) || !_isRepo(segments[1])) {
    throw SubmissionException(
      'Download page: a GitHub link should look like https://github.com/<owner>/<repo>/releases',
    );
  }
  return GitHubReleases(segments[0], segments[1]);
}

/// A Microsoft Store product id: `9` and eleven more, or `XP` and twelve
/// more, letters and digits.
final _microsoftId = RegExp(r'^(9[0-9A-Z]{11}|XP[0-9A-Z]{12})$');

/// Android's rules for an application id: two or more segments, each
/// starting with a letter.
final _applicationId = RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$');

final _appStoreId = RegExp(r'^id(\d{1,12})$');

/// GitHub's rules for an owner: up to 39 letters, digits and `-`, not
/// starting or ending with `-`. The site checks its listings with the same
/// expression (`website/lib/showcase/showcase_apps.dart`; a test there keeps
/// the two equal).
final _owner = RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$');
final _repo = RegExp(r'^[A-Za-z0-9._-]{1,100}$');

/// A repository name: [_repo], but not `.` or `..`, and not ending in
/// `.git`, which GitHub cuts from a name.
bool _isRepo(String name) => _repo.hasMatch(name) && name != '.' && name != '..' && !name.endsWith('.git');

/// A segment of a ref or a folder: no `.` or `..`, and nothing a URL path
/// treats as structure (`/`, `%`, `?`, `#`).
bool _isPathSegment(String segment) => _pathSegment.hasMatch(segment) && segment != '.' && segment != '..';

final _pathSegment = RegExp(r'^[A-Za-z0-9._-]+$');

/// C0 and C1 control characters, line and paragraph separators, and the
/// bidirectional overrides: none belongs in a field, and in the review
/// script's terminal they could rewrite what is shown.
final controlCharacters = RegExp(r'[\x00-\x1F\x7F-\x9F\u2028\u2029\u202A-\u202E\u2066-\u2069]');

/// [controlCharacters] without tab and line breaks, for a text area.
final _multilineControl = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\x9F\u2028\u2029\u202A-\u202E\u2066-\u2069]');

String? _optionalString(Map<Object?, Object?> data, String field, {required int maxLength, bool multiline = false}) {
  final value = data[field];
  if (value == null) return null;
  if (value is! String) throw SubmissionException('$field should be text.');
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.length > maxLength) throw SubmissionException('$field is longer than $maxLength characters.');
  if ((multiline ? _multilineControl : controlCharacters).hasMatch(trimmed)) {
    throw SubmissionException('$field has control characters.');
  }
  return trimmed;
}
