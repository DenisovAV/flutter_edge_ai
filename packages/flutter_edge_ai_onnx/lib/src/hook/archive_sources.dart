// Where the build hook downloads a pinned archive from: an ordered list of
// sources for the same bytes. github.com/microsoft/onnxruntime and
// onnxruntime-genai have returned 404 since 2026-11-17, so an archive lists
// Microsoft's release URL first and this repository's mirror release after
// it. A source that cannot serve the file is skipped; a source that serves
// different bytes is an error, never a reason to try the next one.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Downloads [url] into [dest]. Returns false when the source cannot serve
/// the file (an HTTP status other than 200, or a network error), after
/// saying why through [log]; [dest] is then left absent. Any other failure
/// (the local disk, a permission) is thrown, not reported as an unavailable
/// source.
typedef ArchiveFetch =
    Future<bool> Function(Uri url, File dest, void Function(String) log);

/// The outcome of [fetchPinnedArchive].
final class PinnedArchiveResult {
  const PinnedArchiveResult._(this.source, this.error);

  /// The source whose bytes matched the pin, or null on failure.
  final Uri? source;

  /// Why no source could be used, or null on success.
  final String? error;

  bool get ok => source != null;
}

/// Fetches the archive pinned to [sha256Hex] into [dest] from the first of
/// [sources] that serves it.
///
/// A source that cannot serve the file is skipped. A source that serves bytes
/// whose SHA-256 differs from [sha256Hex] ends the attempt with an error and
/// [dest] deleted: every source is meant to hold the same bytes, so a mismatch
/// is a broken or tampered source, not a reason to look further.
Future<PinnedArchiveResult> fetchPinnedArchive({
  required List<Uri> sources,
  required String sha256Hex,
  required File dest,
  required ArchiveFetch fetch,
  required void Function(String) log,
}) async {
  if (sources.isEmpty) {
    return const PinnedArchiveResult._(null, 'no source is listed');
  }
  final tried = <String>[];
  for (final source in sources) {
    _deleteQuietly(dest, log);
    log('downloading $source ...');
    final served = await fetch(source, dest, log);
    if (!served) {
      tried.add('$source');
      continue;
    }
    if (!dest.existsSync()) {
      log('$source reported a download but left no file');
      tried.add('$source');
      continue;
    }
    final size = dest.lengthSync();
    final actual = (await sha256.bind(dest.openRead()).first).toString();
    if (actual != sha256Hex) {
      dest.deleteSync();
      return PinnedArchiveResult._(
        null,
        'CHECKSUM MISMATCH for $source ($size bytes)\n'
        '  expected: $sha256Hex\n'
        '  actual:   $actual',
      );
    }
    log('checksum verified ($source)');
    return PinnedArchiveResult._(source, null);
  }
  return PinnedArchiveResult._(
    null,
    'not available from any source: ${tried.join(', ')}',
  );
}

/// How one download attempt ended.
final class AttemptResult {
  const AttemptResult.ok()
    : status = 200,
      retryAfter = null,
      error = null,
      permanent = false;

  /// A non-200 [status] answer, with the parsed `Retry-After` when sent.
  const AttemptResult.status(this.status, {this.retryAfter})
    : error = null,
      permanent = false;

  /// A network failure that another attempt may not meet: a refused or reset
  /// connection, a timeout, a dropped transfer.
  const AttemptResult.networkError(this.error)
    : status = null,
      retryAfter = null,
      permanent = false;

  /// A failure that repeating cannot fix: a certificate the system does not
  /// trust, a TLS handshake the server cannot speak, a redirect loop.
  const AttemptResult.permanentError(this.error)
    : status = null,
      retryAfter = null,
      permanent = true;

  final int? status;
  final Duration? retryAfter;
  final String? error;
  final bool permanent;

  bool get isOk => status == 200;

  /// Worth another attempt: a network failure, 429 or a 5xx. A 404 (or any
  /// other 4xx) will not change, so it is not.
  bool get isTransient =>
      (error != null && !permanent) ||
      status == 429 ||
      (status != null && status! >= 500);

  String get describe => error ?? 'HTTP $status';
}

/// One download attempt of [url] into [dest]; see [AttemptResult].
typedef FetchAttempt = Future<AttemptResult> Function(Uri url, File dest);

/// The longest wait a server's `Retry-After` may ask for. A server that asks
/// for more is not retried: the hook moves on to the next source instead of
/// asking again inside the window the server refused.
const maxRetryWait = Duration(seconds: 60);

/// The wait before attempt [nextAttempt] (2 for the first retry): `2 s * 2^(n-2)`
/// plus up to 50 % jitter, or the server's [retryAfter] when that is longer.
/// A `Retry-After` of 0 therefore still waits the backoff.
Duration retryWait(int nextAttempt, Duration? retryAfter, double jitter) {
  final backoff = Duration(
    milliseconds: (2000 * (1 << (nextAttempt - 2)) * (1 + 0.5 * jitter))
        .round(),
  );
  return retryAfter != null && retryAfter > backoff ? retryAfter : backoff;
}

/// Where [parseRetryAfter] clamps a long `Retry-After`: past every limit the
/// hook applies, and small enough that building the [Duration] cannot
/// overflow.
const _retryAfterCeiling = Duration(days: 1);

/// Parses a `Retry-After` value: delay-seconds, or an HTTP date relative to
/// [now]. Null when absent or unreadable; never negative and never more than
/// a day.
Duration? parseRetryAfter(String? value, DateTime now) {
  if (value == null) return null;
  final trimmed = value.trim();
  final seconds = int.tryParse(trimmed);
  if (seconds != null) {
    // Clamped as an int: `Duration(seconds:)` of a 14-digit value wraps
    // around to a negative duration.
    return Duration(
      seconds: seconds.clamp(0, _retryAfterCeiling.inSeconds).toInt(),
    );
  }
  try {
    final delta = HttpDate.parse(trimmed).difference(now);
    if (delta.isNegative) return Duration.zero;
    return delta > _retryAfterCeiling ? _retryAfterCeiling : delta;
  } on Exception {
    return null;
  }
}

/// The longest all the waits of one [fetchWithRetry] call may add up to.
const maxTotalRetryWait = Duration(seconds: 120);

/// How long a connection may take to open, and the response headers to
/// arrive: each of the two steps is bounded by it. The same value as
/// litertlm_dart's `downloadVerified`.
const connectTimeout = Duration(seconds: 30);

/// How long a transfer may go without data: between two chunks of a 200
/// body, and for the whole body of any other status.
const idleTimeout = Duration(seconds: 60);

/// Downloads through [attempt], up to [maxAttempts] times, retrying only what
/// can change: a refused or reset connection, a timeout, a dropped transfer,
/// 429 and 5xx. A 404 or other 4xx, a certificate or other TLS failure and a
/// redirect loop end it at once (the caller then tries the next source). Each
/// retry is logged with the attempt, the reason and the wait. It ends too when
/// a server's `Retry-After` asks for more than [maxRetryWait], or when the
/// next wait would take the total past [maxTotalRetryWait].
/// Returns false when the source cannot serve the file, as [ArchiveFetch]
/// does.
///
/// Time per attempt: up to [connectTimeout] to connect plus [connectTimeout]
/// for the response headers; a status other than 200 then up to
/// [idleTimeout] for its body, about 120 s in all. A 200 body is bounded only
/// per stall ([idleTimeout] without data), not in total: a large archive on a
/// slow link must be allowed to finish.
///
/// The policy differs from litertlm_dart's `downloadVerified` (3 attempts,
/// linear 2 s x n, `Retry-After` ignored): this one is 429-aware, because
/// Maven Central answers 429 with a `Retry-After`. That package is left as it
/// is; the same policy is proposed for it separately.
///
/// Checksum verification is not here: it happens on the downloaded bytes in
/// [fetchPinnedArchive], which never retries a mismatch.
Future<bool> fetchWithRetry(
  Uri url,
  File dest,
  void Function(String) log, {
  FetchAttempt? attempt,
  int maxAttempts = 4,
  Future<void> Function(Duration) sleep = _sleep,
  double Function() jitter = _jitter,
  Duration maxTotal = maxTotalRetryWait,
}) async {
  final run = attempt ?? httpAttempt();
  var waited = Duration.zero;
  for (var n = 1; n <= maxAttempts; n++) {
    final result = await run(url, dest);
    if (result.isOk) return true;
    _deleteQuietly(dest, log);
    if (!result.isTransient) {
      log('download failed (${result.describe}) for $url');
      return false;
    }
    if (n == maxAttempts) {
      log(
        'download failed (${result.describe}) for $url '
        'after $maxAttempts attempts',
      );
      return false;
    }
    final asked = result.retryAfter;
    if (asked != null && asked > maxRetryWait) {
      log(
        'download failed (${result.describe}) for $url: giving up, the server '
        'asked for a wait of ${asked.inSeconds} s (Retry-After), more than '
        'the ${maxRetryWait.inSeconds} s this hook waits',
      );
      return false;
    }
    final wait = retryWait(n + 1, asked, jitter());
    if (waited + wait > maxTotal) {
      final whose = asked != null && asked >= wait
          ? ' (the server\'s Retry-After)'
          : '';
      log(
        'download failed (${result.describe}) for $url: giving up, the next '
        'wait of ${wait.inSeconds} s$whose would pass the '
        '${maxTotal.inSeconds} s budget',
      );
      return false;
    }
    waited += wait;
    log(
      'download failed (${result.describe}) for $url: attempt $n of '
      '$maxAttempts, retrying in ${(wait.inMilliseconds / 1000).toStringAsFixed(1)} s',
    );
    await sleep(wait);
  }
  return false;
}

Future<void> _sleep(Duration d) => Future<void>.delayed(d);

final _random = Random();
double _jitter() => _random.nextDouble();

/// The [ArchiveFetch] the hook uses: an HTTP GET with retries
/// ([fetchWithRetry]), redirects followed (GitHub release assets redirect to
/// signed storage URLs).
Future<bool> httpArchiveFetch(Uri url, File dest, void Function(String) log) =>
    fetchWithRetry(url, dest, log);

/// The real [FetchAttempt]: one HTTP GET per call, redirects followed. The
/// timeouts are parameters for the tests; the hook uses the defaults.
FetchAttempt httpAttempt({
  Duration connect = connectTimeout,
  Duration idle = idleTimeout,
}) =>
    (url, dest) => _httpAttempt(url, dest, connect, idle);

/// One HTTP GET. A status other than 200 and a network failure (socket, TLS,
/// HTTP protocol, a timeout) are results; anything else, a local write
/// failing for one, is thrown: trying again would only repeat it and then
/// blame the network.
Future<AttemptResult> _httpAttempt(
  Uri url,
  File dest,
  Duration connectTimeout,
  Duration idleTimeout,
) async {
  final client = HttpClient()..connectionTimeout = connectTimeout;
  try {
    final HttpClientResponse response;
    try {
      final request = await client.getUrl(url).timeout(connectTimeout);
      request.followRedirects = true;
      response = await request.close().timeout(connectTimeout);
    } on Exception catch (e) {
      final result = _networkResult(e, '');
      if (result == null) rethrow;
      return result;
    }
    if (response.statusCode != 200) {
      final retryAfter = parseRetryAfter(
        _singleHeader(response.headers, HttpHeaders.retryAfterHeader),
        DateTime.now().toUtc(),
      );
      try {
        // Bounded like a transfer: a server that sends the status and then
        // stalls must not hold the hook past the retry budget.
        await response.drain<void>().timeout(idleTimeout);
      } on Exception {
        // The status is what counts.
      }
      return AttemptResult.status(response.statusCode, retryAfter: retryAfter);
    }
    // The file handle is ours to close, and is closed (awaited) before any
    // delete: on Windows an open handle keeps the partial file, and the next
    // attempt writes to the same path.
    final file = await dest.open(mode: FileMode.write);
    Object? failure;
    StackTrace? failureStack;
    try {
      await for (final chunk in response.timeout(
        idleTimeout,
        onTimeout: (sink) => sink.addError(
          TimeoutException('no data for ${idleTimeout.inSeconds} s'),
        ),
      )) {
        await file.writeFrom(chunk);
      }
    } on Exception catch (e, st) {
      failure = e;
      failureStack = st;
    } finally {
      await file.close();
    }
    if (failure != null) {
      if (!_isNetworkError(failure)) {
        Error.throwWithStackTrace(failure, failureStack!);
      }
      return _networkResult(failure, 'download interrupted: ')!;
    }
    return const AttemptResult.ok();
  } finally {
    // force: a timed-out connect or a stalled transfer is still open, and a
    // graceful close would wait for it and keep the hook process alive.
    client.close(force: true);
  }
}

/// The header's value when the response carries it exactly once, else null:
/// `HttpHeaders.value` throws on a repeated header, and two `Retry-After`
/// values are no answer to act on.
String? _singleHeader(HttpHeaders headers, String name) {
  final values = headers[name];
  return values != null && values.length == 1 ? values.single : null;
}

/// [e], a failure of the source or the network, as a result: transient when
/// another attempt may not meet it, permanent otherwise. Null for anything
/// else (the local machine), which the caller rethrows.
AttemptResult? _networkResult(Object e, String prefix) {
  if (_isTransientNetworkError(e)) {
    return AttemptResult.networkError('$prefix$e');
  }
  if (_isNetworkError(e)) return AttemptResult.permanentError('$prefix$e');
  return null;
}

/// A failure of the source or the network, as opposed to the local machine.
bool _isNetworkError(Object e) =>
    e is SocketException ||
    e is HttpException ||
    e is TlsException ||
    e is TimeoutException;

/// A network failure another attempt may not meet: a refused, reset or
/// dropped connection (a TLS handshake cut off included) and a timeout.
/// A redirect loop, an untrusted certificate and a server that does not
/// speak TLS (a captive portal: `WRONG_VERSION_NUMBER`) are met again.
bool _isTransientNetworkError(Object e) =>
    e is SocketException ||
    e is TimeoutException ||
    (e is HttpException && e is! RedirectException) ||
    (e is HandshakeException &&
        '$e'.contains('Connection terminated during handshake'));

/// Deletes a partial or rejected download. A failure is logged, not thrown:
/// a file still held open (Windows) is truncated by the next attempt's
/// write anyway, and if that write fails too, this line explains it.
void _deleteQuietly(File file, void Function(String) log) {
  try {
    if (file.existsSync()) file.deleteSync();
  } on FileSystemException catch (e) {
    log('could not delete the partial download: $e');
  }
}
