import 'dart:io';

import 'package:fluttergemma_website/showcase/submit/submit_form.dart';
import 'package:test/test.dart';

/// The string constant [name] declared in the function's source: the site
/// and the function are separate packages, so the test reads the file.
String _functionConstant(String name) {
  final source = File('functions/lib/src/submission.dart').readAsStringSync();
  final match = RegExp('const $name =\\s*(["\'])(.*?)\\1;', dotAll: true).firstMatch(source);
  if (match == null) fail('functions/lib/src/submission.dart declares no $name');
  return match.group(2)!;
}

void main() {
  test("the form's refusals are the function's, word for word", () {
    expect(missingLinkMessage, _functionConstant('missingLinkMessage'));
    expect(missingNameMessage, _functionConstant('missingNameMessage'));
  });
}
