// Apple Core AI (NpuStack.appleCoreAi, experimental): the device probe's
// rule, where a Flutter app has the dispatch, and the directory LiteRT is
// pointed at. Nothing here loads Core AI.
import 'dart:io';

import 'package:litertlm_dart/src/ffi/apple_coreai_npu.dart';
import 'package:litertlm_dart/src/runtime/load_errors.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:test/test.dart';

void main() {
  group('appleCoreAiDeviceRefusal', () {
    String? refusal({
      String abi = 'macos_arm64',
      String osVersion = 'Version 27.0.1 (Build 26A434)',
      bool coreAi = true,
    }) => appleCoreAiDeviceRefusal(
      abi: abi,
      osVersion: osVersion,
      coreAiPresent: coreAi,
    );

    test('macOS 27 on Apple silicon with Core AI runs it', () {
      expect(refusal(), isNull);
      expect(refusal(osVersion: 'Version 28.1 (Build 27A1)'), isNull);
    });

    test('an older macOS is refused naming both versions', () {
      expect(
        refusal(osVersion: 'Version 26.5.2 (Build 25F84)'),
        'this is macOS 26; Apple Core AI needs macOS 27 or later',
      );
    });

    test('an Intel Mac is refused by its ABI', () {
      expect(refusal(abi: 'macos_x64'), contains('macos_arm64'));
    });

    test('a macOS 27 without the framework is refused', () {
      expect(refusal(coreAi: false), contains(appleCoreAiFramework));
    });

    test('an unreadable version is refused, not guessed', () {
      expect(refusal(osVersion: 'unknown'), contains('could not be read'));
    });
  });

  test('a Flutter app has the dispatch in Contents/Frameworks as a '
      'framework named after the code asset', () {
    expect(
      appAppleCoreAiDispatchBinary('/Apps/Runner.app/Contents/MacOS'),
      '/Apps/Runner.app/Contents/Frameworks/'
      'LiteRtDispatch_AppleCoreAI.framework/LiteRtDispatch_AppleCoreAI',
    );
    expect(npuDispatchLib(NpuStack.appleCoreAi), appleCoreAiDispatchLib);
    expect(appleCoreAiDispatchFileName, 'lib$appleCoreAiDispatchLib.dylib');
  });

  group('the staged dispatch directory', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('coreai_stage'));
    tearDown(() => root.deleteSync(recursive: true));

    test('holds one symlink under LiteRT\'s name, kept across loads, and '
        'nothing else', () {
      final binary = File('${root.path}/framework_binary')
        ..writeAsStringSync('dylib');
      final dir = '${root.path}/stage';
      Directory(dir).createSync();
      File('$dir/libLiteRtDispatch_Other.dylib').writeAsStringSync('stale');

      expect(
        stageDispatchLink(
          dir,
          linkName: appleCoreAiDispatchFileName,
          target: binary.path,
        ),
        dir,
      );
      final entries = Directory(dir).listSync(followLinks: false);
      expect(entries.map((e) => e.path), ['$dir/$appleCoreAiDispatchFileName']);
      final link = Link('$dir/$appleCoreAiDispatchFileName');
      expect(link.targetSync(), binary.path);
      // A regular file through the link, as LiteRT's scan asks.
      expect(FileSystemEntity.typeSync(link.path), FileSystemEntityType.file);

      // Again: the same link stays.
      stageDispatchLink(
        dir,
        linkName: appleCoreAiDispatchFileName,
        target: binary.path,
      );
      expect(Link(link.path).targetSync(), binary.path);
    });

    test('the default directory is per app binary: two apps never clear '
        'each other\'s link', () {
      const app1 = '/Applications/One.app/Contents/Frameworks/x.framework/x';
      const app2 = '/Applications/Two.app/Contents/Frameworks/x.framework/x';
      final one = appleCoreAiStageDir('/tmp/u', app1);
      expect(one, startsWith('/tmp/u/litertlm_dart_npu/apple_coreai-'));
      expect(appleCoreAiStageDir('/tmp/u', app1), one);
      expect(appleCoreAiStageDir('/tmp/u', app2), isNot(one));
    });

    test('another stager making the same link at the same time is success, '
        'one to another binary is not', () {
      final binary = File('${root.path}/framework_binary')
        ..writeAsStringSync('dylib');
      final other = File('${root.path}/other')..writeAsStringSync('other');
      final dir = '${root.path}/stage';
      final linkPath = '$dir/$appleCoreAiDispatchFileName';
      // The link appears between the check and the create (EEXIST).
      expect(
        stageDispatchLink(
          dir,
          linkName: appleCoreAiDispatchFileName,
          target: binary.path,
          beforeCreate: () => Link(linkPath).createSync(binary.path),
        ),
        dir,
      );
      expect(Link(linkPath).targetSync(), binary.path);

      Link(linkPath).deleteSync();
      expect(
        () => stageDispatchLink(
          dir,
          linkName: appleCoreAiDispatchFileName,
          target: binary.path,
          beforeCreate: () => Link(linkPath).createSync(other.path),
        ),
        throwsA(isA<NpuDispatchUnavailableException>()),
      );
    });

    test('a link to another binary is replaced', () {
      final a = File('${root.path}/a')..writeAsStringSync('a');
      final b = File('${root.path}/b')..writeAsStringSync('b');
      final dir = '${root.path}/stage';
      stageDispatchLink(
        dir,
        linkName: 'libLiteRtDispatch_X.dylib',
        target: a.path,
      );
      stageDispatchLink(
        dir,
        linkName: 'libLiteRtDispatch_X.dylib',
        target: b.path,
      );
      expect(Link('$dir/libLiteRtDispatch_X.dylib').targetSync(), b.path);
    });

    test(
      'a directory that cannot be made is NpuDispatchUnavailableException',
      () {
        final file = File('${root.path}/not_a_dir')..writeAsStringSync('');
        expect(
          () => stageDispatchLink(
            '${file.path}/stage',
            linkName: appleCoreAiDispatchFileName,
            target: file.path,
          ),
          throwsA(isA<NpuDispatchUnavailableException>()),
        );
      },
    );
  });

  test('a build without the dispatch says so', () {
    final check = checkAppleCoreAiStack(
      '/nowhere/$appleCoreAiDispatchFileName',
    );
    expect(check.bundled, isFalse);
    expect(check.known, isTrue);
    expect(check.reason, contains('/nowhere/$appleCoreAiDispatchFileName'));
  });

  test('the Core AI stack needs no opt-in and is its dispatch alone', () {
    expect(npuUserDefine(NpuStack.appleCoreAi), isNull);
    expect(npuStackLibs(NpuStack.appleCoreAi, 'macos'), [
      appleCoreAiDispatchLib,
    ]);
  });
}
