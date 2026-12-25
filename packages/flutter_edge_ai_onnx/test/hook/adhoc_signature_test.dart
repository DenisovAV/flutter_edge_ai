@TestOn('mac-os')
library;

import 'dart:io';

import 'package:flutter_edge_ai_onnx/src/hook/adhoc_signature.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;
  late File signed;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('onnx_adhoc_signature');
    final source = File('${tmp.path}/a.c')
      ..writeAsStringSync('int f(void) { return 1; }');
    signed = File('${tmp.path}/signed.dylib');
    _run('clang', [
      '-dynamiclib',
      '-arch',
      'arm64',
      source.path,
      '-o',
      signed.path,
    ]);
    _run('codesign', [
      '--force',
      '--sign',
      '-',
      '--identifier',
      'vendor',
      signed.path,
    ]);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('the same code gives the same bytes, whatever the file name and the '
      'signature before', () {
    final unsigned = signed.copySync('${tmp.path}/unsigned.dylib');
    _run('codesign', ['--remove-signature', unsigned.path]);
    for (final library in [signed, unsigned]) {
      replaceSignatureWithAdHoc(library, identifier: 'libx');
      _run('codesign', ['--verify', '--strict', library.path]);
      final signature = _run('codesign', ['-dvv', library.path]);
      expect(signature, contains('Signature=adhoc'));
      expect(signature, contains('Identifier=libx\n'));
    }
    expect(signed.readAsBytesSync(), unsigned.readAsBytesSync());
  });

  test('a codesign failure throws with the command, exit code and stderr', () {
    final missing = File('${tmp.path}/missing.dylib');
    expect(
      () => replaceSignatureWithAdHoc(missing, identifier: 'libx'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('`codesign --remove-signature ${missing.path}` failed'),
            contains('exit code 1'),
            contains('No such file or directory'),
          ),
        ),
      ),
    );
  });
}

String _run(String executable, List<String> arguments) {
  final result = Process.runSync(executable, arguments);
  if (result.exitCode != 0) {
    throw StateError('$executable $arguments: ${result.stderr}');
  }
  return '${result.stderr}';
}
