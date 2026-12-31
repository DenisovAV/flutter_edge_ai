import 'dart:async';

import 'package:flutter_edge_ai_onnx/src/runtime/runtime_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // The sink a worker isolate starts with. One entry of Android's log is cut
  // at about 4 KB, and an error with its stack is one message.
  test('the default sink prints a message line by line', () {
    final printed = <String>[];
    runZoned(
      () => runtimeLog('load failed: x\n#0 a\n#1 b'),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(printed, ['load failed: x', '#0 a', '#1 b']);
  });

  test('the default sink keeps to its level', () {
    final level = runtimeLogLevel;
    addTearDown(() => runtimeLogLevel = level);
    List<String> printedAt(RuntimeLogLevel level) {
      runtimeLogLevel = level;
      final printed = <String>[];
      runZoned(
        () {
          runtimeLog('info');
          runtimeLog('verbose', verbose: true);
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      return printed;
    }

    expect(printedAt(RuntimeLogLevel.none), isEmpty);
    expect(printedAt(RuntimeLogLevel.info), ['info']);
    expect(printedAt(RuntimeLogLevel.verbose), ['info', 'verbose']);
  });
}
