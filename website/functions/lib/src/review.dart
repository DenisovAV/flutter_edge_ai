/// How the review script shows a stored submission.
library;

import 'submission.dart';

/// [value] as one line of plain text: control characters, line breaks and
/// bidirectional overrides become spaces, so a submitter's text cannot move
/// the cursor, clear the terminal or fake another line of the listing.
String clean(Object? value) =>
    '${value ?? '-'}'.replaceAll(RegExp(r'[\t\n\r]'), ' ').replaceAll(controlCharacters, ' ');

/// The lines the review script prints for submission [id], [data] being the
/// stored document (see `submissionDocument`).
String describeSubmission(String id, Map<String, Object?> data, DateTime createdAt) {
  final play = data['googlePlay'] as Map<String, Object?>?;
  final appStore = data['appStore'] as Map<String, Object?>?;
  return [
    '${clean(id)}  [${clean(data['status'])}]  ${createdAt.toUtc().toIso8601String()}',
    '  name:       ${clean(data['appName'] ?? appStore?['name'])}',
    if (play != null) '  play:       https://play.google.com/store/apps/details?id=${clean(play['applicationId'])}',
    if (appStore != null)
      '  app store:  https://apps.apple.com/app/id${clean(appStore['id'])} (${clean(appStore['ratings'])} ratings)',
    if (appStore?['artworkUrl'] case final String url) '  icon:       ${clean(url)}',
    if (data['microsoftStore'] case {'productId': final id})
      '  microsoft:  https://apps.microsoft.com/detail/${clean(id)}  (exists; no name: check it by hand)',
    // The function checks the stores and GitHub Releases; it only stores a
    // web app and a download page on another site, so they are opened here.
    if (data['webApp'] case {'url': final url}) '  web app:    ${clean(url)}  (NOT CHECKED: open by hand)',
    if (data['download'] case {'url': final url, 'gitHub': {'repository': final repository, 'downloads': final n}})
      n == null
          ? '  download:   ${clean(url)}  (NOT CHECKED (GitHub rate limit): open by hand)'
          : '  download:   ${clean(url)}  (GitHub Releases of ${clean(repository)}, ${clean(n)} downloads)'
    else if (data['download'] case {'url': final url})
      '  download:   ${clean(url)}  (NOT CHECKED: open by hand)',
    '  packages:   ${clean((data['packages'] as List?)?.join(', '))}',
    if (data['source'] case {'repository': final repository, 'pubspecPath': final path, 'packages': final List found})
      '  source:     ${clean(repository)} (${clean(path)}: ${clean(found.join(', '))})',
    '  on device:  ${clean(data['onDevice'])}',
    '  contact:    ${clean(data['email'])}',
    '',
  ].join('\n');
}
