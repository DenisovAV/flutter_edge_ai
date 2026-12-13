// Core reads background_downloader's stored resume data and paused tasks
// through `FileDownloader().downloaderForTesting`, and asks its method channel
// for the native task list: 9.8.0 has no public API for either
// (`taskCanResume` answers true for a running task too, and the public
// `allTasks` adds the paused store). That reach into internals is why core
// caps background_downloader below 9.9.0. A renamed or removed method fails
// core's own compile; what this file holds is the cap, so raising it means
// checking those calls against the new version first
// (`smart_downloader.dart`: `_isDeadPause`, `_hasStoredResumeData`,
// `_discardPartial`; `download_timeout_resume_test.dart` models the channel).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('background_downloader stays capped below the next minor', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec, contains('background_downloader: ">=9.8.0 <9.9.0"'));
  });
}
