/// [token] when [url] is an `https` URL on `huggingface.co` or a subdomain of
/// it, else null: the app's Hugging Face token is sent nowhere else, not to
/// another host whose name contains `huggingface.co`, and not over plain
/// `http`, where anyone on the path could read the header. An empty [token]
/// is none.
///
/// The same rule core applies to the token passed to
/// `FlutterEdgeAi.initialize(huggingFaceToken:)`; core keeps its check
/// internal, so the example has its own copy.
String? huggingFaceTokenFor(String url, String? token) {
  if (token == null || token.isEmpty) return null;
  final uri = Uri.tryParse(url);
  if (uri == null || uri.scheme != 'https') return null;
  final host = uri.host;
  return host == 'huggingface.co' || host.endsWith('.huggingface.co')
      ? token
      : null;
}
