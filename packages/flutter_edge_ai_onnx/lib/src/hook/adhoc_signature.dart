// The code signature of a macOS library, replaced by an ad-hoc one. Flutter
// signs every bundled library with `codesign --force`, which exits 1 when the
// signature it replaces has a signing time and a secure timestamp too far
// apart ("timestamps differ by 181 seconds"), as Microsoft's on ONNX Runtime
// 1.32.0 does. Removing that signature first avoids the comparison. The
// library is not left unsigned: arm64 macOS does not load an unsigned one, and
// Flutter does not sign in every build.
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
