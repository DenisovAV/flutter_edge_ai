import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;

/// Verbosity for flutter_edge_ai's internal logs.
///
/// - [none] — silence this log, the start-up restore notices included.
/// - [info] — lifecycle, errors, non-PII diagnostics (default). Release
///   builds keep one part of this log: the start-up notices about active
///   models that could not be restored.
/// - [verbose] — adds model output / prompts / conversation history (debug
///   builds).
///
/// Some messages are printed in every build whatever logLevel says:
/// warnings about failures the app would not otherwise see, and a few
/// notices (for example the NPU's greedy-decoding note, once per engine, and
/// the hidden-reasoning note, once per chat).
enum EdgeAiLogLevel { none, info, verbose }

/// Active log level. Top-level (Dart-canonical for process-global logger
/// state) so [edgeAiLog] reads it without importing the public facade.
///
/// NOTE: top-level mutables are per-isolate in Dart — a spawned isolate gets
/// its own copy initialized to [EdgeAiLogLevel.info]. Isolate entry points must
/// set this from data passed at spawn (see the embedding worker).
EdgeAiLogLevel edgeAiLogLevel = EdgeAiLogLevel.info;

/// The plugin's debug log. Silent in release builds and under
/// [EdgeAiLogLevel.none]; in debug builds it prints when [level] <=
/// [edgeAiLogLevel].
///
/// Not every message goes through it: the start-up restore notices go
/// through [restoreNotice] (release builds keep them), and some warnings and
/// notices are printed with `print` in every build whatever the
/// level (see [EdgeAiLogLevel]).
///
/// - Release builds: `kDebugMode` is a compile-time `false`, so the body is
///   dead-code-eliminated. (Callers that interpolate a large/hot variable must
///   still guard the CALL SITE with `if (kDebugMode)` to avoid building the
///   string in release.)
/// - Debug builds: the message is sanitized for U+FFFD first, so it can't
///   crash `flutter run` (issue #306).
void edgeAiLog(String message, {EdgeAiLogLevel level = EdgeAiLogLevel.info}) {
  if (!kDebugMode) return;
  if (edgeAiLogLevel == EdgeAiLogLevel.none) return;
  if (level.index > edgeAiLogLevel.index) return;
  debugPrint(sanitizeForLog(message));
}

/// Says that a start-up restore left a kind without its active model, in
/// release builds too: [edgeAiLog] is silent there, where an app would
/// otherwise find its model gone at start without a word. Printed through
/// [debugPrint] (an app that replaces `debugPrint` in release replaces this
/// too), prefixed `flutter_edge_ai: `; silent under [EdgeAiLogLevel.none], as
/// [edgeAiLog] is.
void restoreNotice(String message) {
  if (edgeAiLogLevel == EdgeAiLogLevel.none) return;
  debugPrint('flutter_edge_ai: ${sanitizeForLog(message)}');
}

/// Rewrites U+FFFD (the replacement character) and unpaired UTF-16 surrogates
/// to the literal text `U+FFFD`.
///
/// Both encode to the bytes `0xEF 0xBF 0xBD` on stdout, which `flutter run`'s
/// reader treats as malformed output and aborts on (issue #306). A lone
/// surrogate appears when a `substring`/chunk boundary splits an emoji or other
/// astral character mid-pair.
String sanitizeForLog(String text) {
  var needsWork = false;
  for (var i = 0; i < text.length; i++) {
    final u = text.codeUnitAt(i);
    if (u == 0xFFFD || (u >= 0xD800 && u <= 0xDFFF)) {
      needsWork = true;
      break;
    }
  }
  if (!needsWork) return text;

  final out = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final u = text.codeUnitAt(i);
    if (u == 0xFFFD) {
      out.write('U+FFFD');
    } else if (u >= 0xD800 && u <= 0xDBFF) {
      final hasLow =
          i + 1 < text.length &&
          text.codeUnitAt(i + 1) >= 0xDC00 &&
          text.codeUnitAt(i + 1) <= 0xDFFF;
      if (hasLow) {
        out.writeCharCode(u);
        out.writeCharCode(text.codeUnitAt(i + 1));
        i++;
      } else {
        out.write('U+FFFD');
      }
    } else if (u >= 0xDC00 && u <= 0xDFFF) {
      out.write('U+FFFD');
    } else {
      out.writeCharCode(u);
    }
  }
  return out.toString();
}

/// [error] as a warning prints it: its type and message, never an excerpt of
/// what failed to parse. A [FormatException] from a corrupt stored task quotes
/// its JSON, and those tasks carry core's `Authorization` header.
///
/// Internal to core.
String describeError(Object error) => switch (error) {
  FormatException(:final message) => 'FormatException: $message',
  PlatformException(:final code, :final message) =>
    'PlatformException($code${message == null ? '' : ': $message'})',
  Error() => '$error',
  _ => '${error.runtimeType}',
};

/// A failure the app would not otherwise see, printed in release builds too,
/// with [stackTrace] when there is one.
///
/// Internal to core.
void warnInRelease(String message, [StackTrace? stackTrace]) {
  final trace = stackTrace == null ? '' : '\n$stackTrace';
  // ignore: avoid_print
  print('[flutter_edge_ai] WARNING: ${sanitizeForLog('$message$trace')}');
}

/// Why a stored value could not be decoded, for a log or a restore notice,
/// without the value: a [FormatException] quotes its input, and a stored
/// identity can hold a signed URL. Names the kind of failure and, for JSON,
/// where it is.
String decodeFailureForLog(Object error) => switch (error) {
  FormatException(:final offset?) => 'it is not valid JSON at offset $offset',
  FormatException() => 'it is not valid JSON',
  _ => 'it could not be decoded (${error.runtimeType})',
};

/// A stored schema version for a restore notice: the number when it is an
/// `int`, else only that it is not one. Core writes it as an int, so anything
/// else is corrupted or foreign data, which may hold a signed URL.
String schemaVersionForLog(Object? version) =>
    version is int ? '$version' : '(not a number)';
