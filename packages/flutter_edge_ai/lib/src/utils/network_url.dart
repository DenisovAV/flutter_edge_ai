/// Whether [a] and [b] fetch the same file as the install rule sees it:
/// compared without their query, fragment and credentials, so a refreshed
/// signed link, or `?download=true`, is the same model — and so is a version
/// told apart only by the query (`…/uc?id=A` and `…/uc?id=B`). Whether a
/// finished download may stand for a requested one is the stricter
/// [sameDownloadSource].
///
/// Internal to core.
bool sameNetworkUrl(String a, String b) => _withoutQuery(a) == _withoutQuery(b);

/// Whether a file downloaded from [downloaded] may stand for one requested
/// from [requested] (#873).
///
/// Stricter than [sameNetworkUrl]: the query is compared too, so `…/uc?id=A`
/// and `…/uc?id=B` are different files. Only the parameters a refreshed signed
/// link changes are left out, and only on a link signed that way:
/// - `X-Amz-*` and `X-Goog-*` (AWS and Google Cloud Storage V4) on any link;
/// - `AWSAccessKeyId` / `GoogleAccessId` with `Signature` and `Expires`, when
///   the link carries one of the two ids (V2);
/// - CloudFront's `Key-Pair-Id`, `Policy`, `Signature` and `Expires`, when it
///   carries `Key-Pair-Id`;
/// - the Azure SAS parameters (`sv`, `st`, `se`, `sr`, `sp`, `sig`, `spr`,
///   `sip`) on `*.blob.core.windows.net`, or when the link carries `sig`.
///
/// Fragment and credentials are ignored, and so is the order of the
/// parameters.
///
/// Internal to core.
bool sameDownloadSource(String downloaded, String requested) =>
    downloadSourceKey(downloaded) == downloadSourceKey(requested);

/// [url] as [sameDownloadSource] compares it: no credentials, no fragment, no
/// signing parameters, the rest of the query sorted. For the comparison only:
/// it can still hold a token (`?alt=media&token=…`), so logs use [urlForLog].
///
/// Internal to core.
String downloadSourceKey(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return url;
  final signing = _signingParametersOf(uri);
  final kept = <String>[
    for (final entry in uri.queryParametersAll.entries)
      if (!signing.contains(entry.key.toLowerCase()))
        for (final value in entry.value)
          '${Uri.encodeQueryComponent(entry.key)}='
              '${Uri.encodeQueryComponent(value)}',
  ]..sort();
  final base = _withoutQuery(url);
  return kept.isEmpty ? base : '$base?${kept.join('&')}';
}

/// [url] as core prints it: scheme, host, port and path only. No query, which
/// can carry a token or a key (`?alt=media&token=…`, `access_token`,
/// `key=…`), no fragment and no credentials. A URL that does not parse is not
/// printed at all.
///
/// Internal to core.
String urlForLog(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
    return '(a URL that does not parse)';
  }
  return _withoutQuery(url);
}

/// The lower-cased names of [uri]'s query parameters that a refreshed signed
/// link changes; see [sameDownloadSource].
Set<String> _signingParametersOf(Uri uri) {
  final names = {
    for (final name in uri.queryParametersAll.keys) name.toLowerCase(),
  };
  final signing = {
    for (final name in names)
      if (name.startsWith('x-amz-') || name.startsWith('x-goog-')) name,
  };
  if (names.contains('awsaccesskeyid') || names.contains('googleaccessid')) {
    signing.addAll(const {
      'awsaccesskeyid',
      'googleaccessid',
      'signature',
      'expires',
    });
  }
  if (names.contains('key-pair-id')) {
    signing.addAll(const {'key-pair-id', 'policy', 'signature', 'expires'});
  }
  if (uri.host.toLowerCase().endsWith('.blob.core.windows.net') ||
      names.contains('sig')) {
    signing.addAll(const {'se', 'sig', 'sip', 'sp', 'spr', 'sr', 'st', 'sv'});
  }
  return signing;
}

String _withoutQuery(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return url;
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
  ).toString();
}

/// Whether [url] is on Hugging Face over HTTPS, so core attaches the token
/// passed to `FlutterEdgeAi.initialize(huggingFaceToken:)` to it: its scheme
/// is `https` and its host is `huggingface.co` or ends in `.huggingface.co`.
/// A host that only contains the name (`huggingface.co.example.com`,
/// `myhuggingface.co`) does not get it, nor does a plain `http` URL, whose
/// header anyone on the path could read, nor a URL that does not parse.
///
/// Internal to core.
bool isHuggingFaceUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https') return false;
  final host = uri.host;
  return host == 'huggingface.co' || host.endsWith('.huggingface.co');
}
