// Item 3 of the PR 1 review: a probe answers absent only on positive
// evidence (the directory lists and the name is not in it); an error is
// unknown, never absent.
//
// Run: flutter test test/core/storage/io_artifact_bytes_test.dart

import 'dart:io';

import 'package:flutter_edge_ai/src/infrastructure/io_artifact_bytes.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late IoArtifactBytes bytes;
  setUp(() {
    root = Directory.systemTemp.createTempSync('io_probe_');
    bytes = IoArtifactBytes(legacyRoot: () async => root.path);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('a file: present, with its size', () async {
    File('${root.path}/m.task').writeAsBytesSync(List.filled(7, 0));
    final probe = await bytes.probe('legacy:m.task');
    expect((probe.presence, probe.sizeBytes), (ArtifactPresence.present, 7));
  });

  test('a name its listed directory does not hold: absent', () async {
    expect(
      (await bytes.probe('legacy:gone.task')).presence,
      ArtifactPresence.absent,
    );
  });

  test('a directory that is not there: unknown, never absent', () async {
    expect(
      (await bytes.probe('legacy:nowhere/m.task')).presence,
      ArtifactPresence.unknown,
    );
  });

  test('a directory that cannot be listed: unknown', () async {
    if (Platform.isWindows) return;
    final locked = Directory('${root.path}/locked')..createSync();
    Process.runSync('chmod', ['000', locked.path]);
    addTearDown(() => Process.runSync('chmod', ['755', locked.path]));
    expect(
      (await bytes.probe('legacy:locked/m.task')).presence,
      ArtifactPresence.unknown,
    );
  });

  test('a legacy root that cannot be resolved: unknown', () async {
    final broken = IoArtifactBytes(
      legacyRoot: () async => throw StateError('no path_provider'),
    );
    expect(
      (await broken.probe('legacy:m.task')).presence,
      ArtifactPresence.unknown,
    );
  });

  test('a bundle resource and web keys: unknown', () async {
    for (final key in ['bundle:m.task', 'cache:c|k', 'opfs:m.task']) {
      expect((await bytes.probe(key)).presence, ArtifactPresence.unknown);
    }
  });
}
