// The runtime side's debug log, behind one settable sink: lib/src/ffi and
// lib/src/runtime log through [runtimeLog] and import neither Flutter nor
// core. Not exported.
//
// A top-level is per isolate, so a spawned worker starts from the
// initializers: the default sink, which prints, filtered by
// [runtimeLogLevel]. The clients hand each worker [currentRuntimeLogLevel] of
// the spawner. The adapter (`runtime_log_binding.dart`) points the app
// isolate's sink and level at core's `edgeAiLog` and `edgeAiLogLevel`.

/// Neither a release nor a profile build: Flutter's `kDebugMode`, a constant,
/// so a release build drops the code behind it.
const bool _isDebugBuild =
    !bool.fromEnvironment('dart.vm.product') &&
    !bool.fromEnvironment('dart.vm.profile');

/// How much [runtimeLog] lets through: nothing, [info] messages, or [info]
/// and [verbose] ones (model output, prompts, native log contents).
enum RuntimeLogLevel { none, info, verbose }

/// Where [runtimeLog] sends a message. [verbose] marks model output, prompts
/// and native log contents; everything else is info.
typedef RuntimeLogSink = void Function(String message, {bool verbose});

/// The level of this isolate's default sink. Set from the spawner's
/// [currentRuntimeLogLevel] in each isolate the runtime spawns.
RuntimeLogLevel runtimeLogLevel = RuntimeLogLevel.info;

/// Where [currentRuntimeLogLevel] reads the level from, when not
/// [runtimeLogLevel]: the adapter points it at core's `edgeAiLogLevel`.
RuntimeLogLevel Function()? runtimeLogLevelSource;

/// The level this isolate logs at now, to hand to an isolate it spawns.
RuntimeLogLevel currentRuntimeLogLevel() =>
    runtimeLogLevelSource?.call() ?? runtimeLogLevel;

void _printSink(String message, {bool verbose = false}) {
  final level = currentRuntimeLogLevel();
  if (level == RuntimeLogLevel.none) return;
  if (verbose && level != RuntimeLogLevel.verbose) return;
  // Line by line, as Flutter's `debugPrint`: Android's log cuts one long
  // entry, and an error with its stack is one message.
  // ignore: avoid_print
  sanitizeForLog(message).split('\n').forEach(print);
}

/// The sink [runtimeLog] writes to in this isolate; [print], filtered by
/// [currentRuntimeLogLevel], unless replaced.
RuntimeLogSink runtimeLogSink = _printSink;

/// Logs [message] through [runtimeLogSink], in debug builds only: the
/// constant check lets a release build drop the call and its message.
void runtimeLog(String message, {bool verbose = false}) {
  if (!_isDebugBuild) return;
  runtimeLogSink(message, verbose: verbose);
}

/// [text] with every lone UTF-16 surrogate and U+FFFD written as `U+FFFD`, so
/// a log line cut inside a character prints. A copy of core's
/// `sanitizeForLog`, which the runtime cannot import.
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
