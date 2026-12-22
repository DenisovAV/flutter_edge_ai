import 'dart:io';

import 'package:test/test.dart';

/// The raw expression of `final <name> = RegExp(r'…');` in [path].
String _regExp(String path, String name) {
  final source = File(path).readAsStringSync();
  final match = RegExp("final $name = RegExp\\(r'([^']*)'\\);").firstMatch(source);
  if (match == null) fail('$path declares no $name');
  return match.group(1)!;
}

void main() {
  test("the listings' GitHub rules are the submission function's", () {
    const site = 'lib/showcase/showcase_apps.dart';
    const function = 'functions/lib/src/submission.dart';
    expect(_regExp(site, '_gitHubOwner'), _regExp(function, '_owner'));
    expect(_regExp(site, '_gitHubRepo'), _regExp(function, '_repo'));
  });
}
