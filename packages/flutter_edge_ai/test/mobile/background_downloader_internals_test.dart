// Core reads background_downloader's stored resume data and paused tasks
// through `FileDownloader().downloaderForTesting`: 9.8.0 has no public API for
// either (`taskCanResume` answers true for a running task too). That reach
// into internals is why core caps background_downloader below 9.9.0. This
// file holds the two together: raising the cap needs these calls checked
// against the new version first.
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('background_downloader stays capped below the next minor', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec, contains('background_downloader: ">=9.8.0 <9.9.0"'));
  });

  test('the internals core reads still exist', () {
    // ignore: invalid_use_of_visible_for_testing_member
    final native = FileDownloader().downloaderForTesting;
    expect(native.getResumeData, isA<Future<ResumeData?> Function(String)>());
    expect(native.getPausedTask, isA<Future<Task?> Function(String)>());
    expect(native.removeResumeData, isA<Future<void> Function([String?])>());
  });
}
