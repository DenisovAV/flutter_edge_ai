// The v2 root (design 4.6, Q9): where it is on each platform, that open()
// creates installs/ and sets the backup exclusion, and that a failure is a
// typed V2RootException.
//
// Run: flutter test test/core/storage/v2_root_test.dart

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/src/infrastructure/io_v2_root.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Windows: %LOCALAPPDATA%\\<company>\\<product>\\flutter_edge_ai', () {
    test('the per-app segments path_provider derives, under Local', () {
      expect(
        windowsV2RootPath(
          applicationSupport: r'C:\Users\me\AppData\Roaming\Acme\Chat',
          environment: {
            'APPDATA': r'C:\Users\me\AppData\Roaming',
            'LOCALAPPDATA': r'C:\Users\me\AppData\Local',
          },
        ),
        r'C:\Users\me\AppData\Local\Acme\Chat\flutter_edge_ai',
      );
    });

    test('a relative LOCALAPPDATA falls back to USERPROFILE', () {
      expect(
        windowsV2RootPath(
          applicationSupport: r'C:\Users\me\AppData\Roaming\Acme\Chat',
          environment: {
            'APPDATA': r'C:\Users\me\AppData\Roaming',
            'LOCALAPPDATA': r'Users\me\AppData\Local',
            'USERPROFILE': r'C:\Users\me',
          },
        ),
        r'C:\Users\me\AppData\Local\Acme\Chat\flutter_edge_ai',
      );
    });

    test('application support outside APPDATA keeps its last two segments', () {
      expect(
        windowsV2RootPath(
          applicationSupport: r'D:\Roaming\Acme\Chat',
          environment: {'LOCALAPPDATA': r'C:\L'},
        ),
        r'C:\L\Acme\Chat\flutter_edge_ai',
      );
    });

    test('no Local base at all: under application support', () {
      expect(
        windowsV2RootPath(
          applicationSupport: r'C:\R\Acme\Chat',
          environment: const {},
        ),
        r'C:\R\Acme\Chat\flutter_edge_ai',
      );
    });
  });

  group('IoV2Root', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('v2_root_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test(
      'open() creates installs/ and excludes the root from backup',
      () async {
        final excluded = <String>[];
        final root = IoV2Root(
          resolve: () async => '${tmp.path}/flutter_edge_ai',
          excludeFromBackup: (path) async => excluded.add(path),
        );
        await root.open();
        expect(
          Directory('${tmp.path}/flutter_edge_ai/installs').existsSync(),
          isTrue,
        );
        expect(excluded, ['${tmp.path}/flutter_edge_ai']);
        expect(root.path, '${tmp.path}/flutter_edge_ai');
        // Every open sets it again: file operations can reset the value.
        await root.open();
        expect(excluded, hasLength(2));
      },
    );

    test('a root that cannot be resolved is a typed failure', () async {
      final root = IoV2Root(
        resolve: () async => throw StateError('before first unlock'),
        excludeFromBackup: (_) async {},
      );
      await expectLater(root.open(), throwsA(isA<V2RootException>()));
      expect(() => root.path, throwsStateError);
    });

    test('a failed backup exclusion is surfaced', () async {
      final root = IoV2Root(
        resolve: () async => tmp.path,
        excludeFromBackup: (_) async => throw PlatformException(code: 'X'),
      );
      await expectLater(root.open(), throwsA(isA<V2RootException>()));
    });

    test('the default root on a desktop host is application support '
        '/flutter_edge_ai, and the exclusion goes through the channel on '
        'Apple', () async {
      PathProviderPlatform.instance = _Support(tmp.path);
      expect(
        await defaultV2RootPath(),
        Platform.isWindows ? isNotEmpty : '${tmp.path}/flutter_edge_ai',
      );
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('flutter_gemma_bundled'),
            (call) async {
              calls.add(call);
              return null;
            },
          );
      await setExcludedFromBackup('/x');
      expect(calls.single.method, 'setExcludedFromBackup');
      expect(calls.single.arguments, {'path': '/x'});
    });
  });
}

final class _Support extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _Support(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}
