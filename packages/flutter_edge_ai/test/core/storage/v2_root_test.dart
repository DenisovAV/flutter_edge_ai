// Install storage v2: the v2 root per platform (design 4.6, 22).
//
// Run: flutter test test/core/storage/v2_root_test.dart

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show ModelStorageException;
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_gemma_bundled');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory temp;
  late List<MethodCall> calls;
  late Object? Function(MethodCall call) answer;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('fea_v2_root_');
    PathProviderPlatform.instance = _Paths(temp.path);
    calls = [];
    answer = (_) => null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await temp.delete(recursive: true);
  });

  test('a file of an installation, a directory member included, has the '
      'separators of the platform', () {
    expect(
      v2FilePath(
        r'C:\Users\me\AppData\Local\flutter_edge_ai.v2\_\Notes',
        '0123456789abcdef',
        'phi/model.onnx',
        context: p.windows,
      ),
      r'C:\Users\me\AppData\Local\flutter_edge_ai.v2\_\Notes\installs'
      r'\0123456789abcdef\phi\model.onnx',
    );
    expect(
      v2FilePath('/data', '0123456789abcdef', 'a.task', context: p.posix),
      '/data/installs/0123456789abcdef/a.task',
    );
  });

  group('Windows', () {
    const local = r'C:\Users\me\AppData\Local';

    test('the company and product path_provider derives, under a fixed '
        'segment of Local AppData', () {
      expect(
        windowsV2Root(localAppData: local, appCacheDir: '$local\\Acme\\Notes'),
        r'C:\Users\me\AppData\Local\flutter_edge_ai.v2\Acme\Notes',
      );
    });

    test('an executable with no company name gets `_`', () {
      expect(
        windowsV2Root(localAppData: local, appCacheDir: '$local\\Notes'),
        r'C:\Users\me\AppData\Local\flutter_edge_ai.v2\_\Notes',
      );
    });

    test('a product named flutter_edge_ai stays apart from every app\'s '
        'root', () {
      expect(
        windowsV2Root(
          localAppData: local,
          appCacheDir: '$local\\flutter_edge_ai',
        ),
        r'C:\Users\me\AppData\Local\flutter_edge_ai.v2\_\flutter_edge_ai',
      );
    });

    test('an app directory outside Local AppData is refused', () {
      expect(
        () => windowsV2Root(
          localAppData: local,
          appCacheDir: r'D:\elsewhere\Notes',
        ),
        throwsA(isA<ModelStorageException>()),
      );
    });
  });

  test(
    'Android: no_backup/flutter_edge_ai, from the bundled channel',
    () async {
      final host = TargetPlatform.android;
      final noBackup = p.join(temp.path, 'no_backup');
      answer = (call) => call.method == 'getNoBackupFilesDir' ? noBackup : null;

      final root = await openV2Root(platform: host);

      expect(root, p.join(noBackup, 'flutter_edge_ai'));
      expect(Directory(root).existsSync(), isTrue);
      expect([for (final c in calls) c.method], ['getNoBackupFilesDir']);
    },
  );

  test('Android: no no_backup directory from the channel is a v2Root '
      'failure that says so', () async {
    answer = (_) => null;
    await expectLater(
      openV2Root(platform: TargetPlatform.android),
      throwsA(
        isA<ModelStorageException>()
            .having((e) => e.operation, 'operation', 'v2Root')
            .having((e) => e.message, 'message', contains('no_backup')),
      ),
    );
  });

  test('iOS: Application Support, excluded from backup', () async {
    final root = await openV2Root(platform: TargetPlatform.iOS);

    expect(root, p.join(temp.path, 'support', 'flutter_edge_ai'));
    expect(Directory(root).existsSync(), isTrue);
    expect(calls.single.method, 'setExcludedFromBackup');
    expect(calls.single.arguments, {'path': root});
  });

  test('macOS: Application Support, not flagged, as 2.8\'s storage is not '
      '(no channel call: a host test needs no answer)', () async {
    final root = await openV2Root(platform: TargetPlatform.macOS);

    expect(root, p.join(temp.path, 'support', 'flutter_edge_ai'));
    expect(calls, isEmpty);
  });

  test('Linux: application support, no backup flag', () async {
    final host = TargetPlatform.linux;

    final root = await openV2Root(platform: host);

    expect(root, p.join(temp.path, 'support', 'flutter_edge_ai'));
    expect(Directory(root).existsSync(), isTrue);
    expect(calls, isEmpty);
  });

  test(
    'a root backup flag that fails is said in release builds, with the '
    'error\'s text, and the root opens: no read depends on it (D3)',
    () async {
      answer = (_) => throw PlatformException(
        code: 'BACKUP_FLAG_FAILED',
        message: 'The file couldn\u2019t be saved.',
      );
      final printed = <String>[];
      final root = await runZoned(
        () => openV2Root(platform: TargetPlatform.iOS),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(root, p.join(temp.path, 'support', 'flutter_edge_ai'));
      expect(printed, [
        allOf(contains('WARNING'), contains('couldn\u2019t be saved')),
      ]);
    },
  );

  test('excludeFromBackup says the platform\'s error text when the flag '
      'fails', () async {
    answer = (_) => throw PlatformException(
      code: 'BACKUP_FLAG_FAILED',
      message: 'no such directory',
    );
    await expectLater(
      excludeFromBackup(temp.path, platform: TargetPlatform.iOS),
      throwsA(
        isA<ModelStorageException>()
            .having((e) => e.operation, 'operation', 'v2BackupFlag')
            .having((e) => e.message, 'message', contains('no such directory')),
      ),
    );
  });

  test('a directory that cannot be created is said as such', () async {
    final host = TargetPlatform.linux;
    // A file where the root's parent directory would be.
    File(p.join(temp.path, 'support')).writeAsStringSync('');

    await expectLater(
      openV2Root(platform: host),
      throwsA(
        isA<ModelStorageException>().having(
          (e) => e.operation,
          'operation',
          'v2Root',
        ),
      ),
    );
  });

  test('the host platform is the operating system the process runs on, not '
      'the debug target', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(
      hostPlatform(),
      Platform.isMacOS
          ? TargetPlatform.macOS
          : Platform.isWindows
          ? TargetPlatform.windows
          : TargetPlatform.linux,
    );
  });

  test('excludeFromBackup flags a directory on iOS only', () async {
    for (final other in [
      TargetPlatform.android,
      TargetPlatform.macOS,
      TargetPlatform.linux,
      TargetPlatform.windows,
    ]) {
      await excludeFromBackup(temp.path, platform: other);
    }
    expect(calls, isEmpty);

    await excludeFromBackup(temp.path, platform: TargetPlatform.iOS);
    expect(calls.single.arguments, {'path': temp.path});
  });
}

class _Paths extends PathProviderPlatform {
  _Paths(this.base);

  final String base;

  @override
  Future<String?> getApplicationSupportPath() async => p.join(base, 'support');

  @override
  Future<String?> getApplicationDocumentsPath() async => p.join(base, 'docs');

  @override
  Future<String?> getTemporaryPath() async => base;
}
