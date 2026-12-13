import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// App code calling the experimental refs with no ignore. Written next to
/// these tests for the run and deleted after it: a file kept in the app
/// would fail its own analysis. It has to be another package than
/// genkit_flutter_edge_ai: the analyzer does not report
/// experimental_member_use inside the package that declares the member.
const _appCode = '''
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

final imageRef = flutterEdgeAi.imageGenerator();
final deciderRef = flutterEdgeAi.decider('route');
''';

/// Decision 3: `@experimental` on the image generation and decider refs
/// reaches an app: analyzing code that calls them, with no ignore, reports
/// `experimental_member_use` at each call.
void main() {
  test(
    'calling imageGenerator() and decider() is experimental_member_use',
    () async {
      final file = File('test/_experimental_refs_check_$pid.dart');
      await file.writeAsString(_appCode);
      try {
        final root = Platform.environment['FLUTTER_ROOT'];
        final dart = root == null || root.isEmpty ? 'dart' : '$root/bin/dart';
        final result = await Process.run(dart, [
          'analyze',
          '--format=machine',
          file.path,
        ]);
        final output = '${result.stdout}${result.stderr}';
        final hits = output
            .split('\n')
            .where((line) => line.contains('EXPERIMENTAL_MEMBER_USE'))
            .toList();
        expect(hits, hasLength(2), reason: output);
      } finally {
        await file.delete();
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
