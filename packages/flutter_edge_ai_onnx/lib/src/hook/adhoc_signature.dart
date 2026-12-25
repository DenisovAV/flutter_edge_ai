// Replace the vendor signature on a staged macOS library with an ad-hoc
// signature so Flutter can re-sign the library with `codesign --force`. On some
// macOS versions, replacing the ONNX Runtime 1.32.0 vendor signature directly
// fails because its signing time and secure timestamp differ by 181 seconds.
import 'dart:io';

/// Replaces whatever signature [library] has, if any, by an ad-hoc one, in
/// place.
///
/// [identifier] is given to codesign so that the result depends on the code
/// alone; by default codesign derives it from the file's name.
///
/// Throws [StateError] when codesign fails.
void replaceSignatureWithAdHoc(File library, {required String identifier}) {
  _codesign(['--remove-signature', library.path]);
  _codesign([
    '--sign',
    '-',
    '--timestamp=none',
    '--identifier',
    identifier,
    library.path,
  ]);
}

void _codesign(List<String> arguments) {
  final result = Process.runSync('codesign', arguments);
  if (result.exitCode == 0) return;
  throw StateError(
    'flutter_edge_ai_onnx: `codesign ${arguments.join(' ')}` failed with exit '
    'code ${result.exitCode}: ${result.stderr}',
  );
}
