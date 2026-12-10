// InstallationFiles and ModelFileRole (install storage v2, PR 10; design
// 6.5, 12.1).
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final read = <String>[];
  final files = InstallationFiles(
    installationId: 'decision:0123456789abcdef',
    paths: {'laya.task': '/root/i/01234567/laya.task'},
    sha256: {'laya.task': 'ab' * 32},
    read: (path) async {
      read.add(path);
      return Uint8List.fromList([1, 2, 3]);
    },
  );

  test('a file is found by its name: its path, URI, bytes and hash', () async {
    expect(files.files, ['laya.task']);
    expect(files.path('laya.task'), '/root/i/01234567/laya.task');
    expect(
      await files.url('laya.task'),
      Uri.file('/root/i/01234567/laya.task'),
    );
    expect(await files.readBytes('laya.task'), [1, 2, 3]);
    expect(read, ['/root/i/01234567/laya.task']);
    expect(files.sha256Of('laya.task'), 'ab' * 32);
  });

  test('a name that is not one of its files is an ArgumentError', () {
    expect(() => files.path('other.task'), throwsArgumentError);
    expect(() => files.sha256Of('other.task'), throwsArgumentError);
    expect(files.readBytes('other.task'), throwsArgumentError);
  });

  test('ModelFileRole is a value: equal by name', () {
    expect(const ModelFileRole('model'), ModelFileRole.model);
    // ignore: prefer_const_constructors
    expect(ModelFileRole('model').hashCode, ModelFileRole.model.hashCode);
    expect(const ModelFileRole('vocab'), isNot(ModelFileRole.model));
  });
}
