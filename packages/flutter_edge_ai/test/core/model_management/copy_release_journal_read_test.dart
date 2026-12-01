// Review item 8 of PR 1: a copy-release journal that cannot be read is not
// an empty journal. releasePendingCopies leaves it untouched; only a value
// that is not a journal is dropped.
//
// Run: flutter test test/core/model_management/copy_release_journal_read_test.dart

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/model_management/storage/copy_release_journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:io';

final class _Journal implements CopyReleaseJournal {
  _Journal(this.value, {this.readFails = false});
  String? value;
  final bool readFails;
  final writes = <String?>[];

  @override
  Future<String?> read() async {
    if (readFails) throw StateError('read failed');
    return value;
  }

  @override
  Future<void> write(String? encoded) async {
    writes.add(encoded);
    value = encoded;
  }
}

final class _Paths extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _Paths(this.dir);
  final String dir;
  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('copy_journal_');
    PathProviderPlatform.instance = _Paths(dir.path);
    ServiceRegistry.reset();
  });
  tearDown(() {
    ServiceRegistry.reset();
    dir.deleteSync(recursive: true);
  });

  const entry = '[{"name":"m.task","path":"m.task","size":1,"modifiedMs":1}]';

  test('a read that fails throws: it is not an empty journal', () async {
    await expectLater(
      copyReleaseJournalLength(_Journal(entry, readFails: true)),
      throwsStateError,
    );
  });

  test('a value that is not a journal reads as empty', () async {
    expect(await copyReleaseJournalLength(_Journal('{not json')), 0);
    expect(await copyReleaseJournalLength(_Journal('{"a":1}')), 0);
    expect(await copyReleaseJournalLength(_Journal(entry)), 1);
  });

  test('releasePendingCopies over a journal it cannot read writes nothing '
      'back', () async {
    final journal = _Journal(entry, readFails: true);
    await ServiceRegistry.initialize(copyReleaseJournal: journal);
    await releasePendingCopies();
    expect(journal.writes, isEmpty);
  });
}
