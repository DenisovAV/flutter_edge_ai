// LoraActivationGuard as it runs on Windows, on any host: files keyed by a
// fake of LiteRT-LM's key (volume, file index, size), and a read of that key
// that fails where the guard must still refuse what LiteRT-LM may have broken.
@TestOn('vm')
library;

import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart'
    show LiteRtLmNativeException, LoraConfig;
import 'package:litertlm_dart/src/api/lora_activation_guard.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Map<String, String> keys;
  late Set<String> unreadable;
  late List<String?> activations;
  late Set<String> failing;
  late List<int> discarded;
  late LoraActivationGuard guard;
  var made = 0;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lora_guard_windows');
    keys = {};
    unreadable = {};
    activations = [];
    failing = {};
    discarded = [];
    made = 0;
    guard = LoraActivationGuard(
      windows: true,
      windowsKey: (path) {
        if (unreadable.contains(path)) {
          throw FileSystemException('Cannot read', path, const OSError('', 21));
        }
        return keys[path];
      },
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  String file(String name, String key) {
    final path = '${dir.path}/$name';
    File(path).writeAsBytesSync([1, 2, 3]);
    keys[path] = key;
    return path;
  }

  Future<LoraActivationFailure?> activate({
    String? loraPath,
    String? audioLoraPath,
  }) async {
    final path = loraPath ?? audioLoraPath;
    activations.add(path);
    if (!failing.contains(path)) return null;
    return (
      error: LiteRtLmNativeException('lora.cc:135 for $path'),
      stack: StackTrace.current,
    );
  }

  Future<int> open(
    LoraConfig lora, {
    void Function()? during,
    Object? failure,
  }) => guard.open(lora, activate, () async {
    during?.call();
    if (failure != null) _throwFromCreate(failure);
    return ++made;
  }, (created) async => discarded.add(created));

  Matcher refused(String path, String text) => throwsA(
    isA<ArgumentError>()
        .having((e) => e.invalidValue, 'invalidValue', path)
        .having((e) => '${e.message}', 'message', contains(text)),
  );

  test('a failed file is refused by its key: another path with the key is '
      'refused, a file of the same size with its own key is tried', () async {
    final bad = file('bad.tflite', 'vol:1:idx:0:7:size:0:3');
    final link = file('link.tflite', 'vol:1:idx:0:7:size:0:3');
    final copy = file('copy.tflite', 'vol:1:idx:0:8:size:0:3');
    failing.add(bad);
    await expectLater(
      open(LoraConfig(loraPath: bad)),
      refused(bad, 'activation failed'),
    );
    await expectLater(
      open(LoraConfig(loraPath: link)),
      refused(link, 'lora.cc:135'),
    );
    expect(await open(LoraConfig(loraPath: copy)), isPositive);
    expect(activations, [bad, copy]);
  });

  test('a create that fails while a file cannot be read refuses that path, '
      'records the other changed file and keeps LiteRT-LM\'s error and '
      'stack', () async {
    final text = file('text.tflite', 'vol:1:idx:0:1:size:0:3');
    final audio = file('audio.tflite', 'vol:1:idx:0:2:size:0:3');
    final lora = LoraConfig(loraPath: text, audioLoraPath: audio);
    final native = LiteRtLmNativeException('Failed to create conversation');
    StackTrace? thrownAt;
    Object? error;
    try {
      await open(
        lora,
        during: () {
          // The text file is rewritten (a new key); the audio file's
          // identity cannot be read.
          keys[text] = 'vol:1:idx:0:9:size:0:3';
          unreadable.add(audio);
        },
        failure: native,
      );
    } on Object catch (e, stack) {
      error = e;
      thrownAt = stack;
    }
    expect(
      error,
      isA<ArgumentError>()
          .having((e) => e.invalidValue, 'invalidValue', audio)
          .having(
            (e) => '${e.message}',
            'message',
            allOf(
              contains('Failed to create conversation'),
              contains('could not be read'),
            ),
          ),
    );
    expect('$thrownAt', contains('_throwFromCreate'));
    unreadable.clear();
    final before = activations.length;
    // The audio path is refused by its path, even with a new key.
    keys[audio] = 'vol:1:idx:0:5:size:0:3';
    await expectLater(
      open(LoraConfig(audioLoraPath: audio)),
      refused(audio, 'could not be read'),
    );
    // The text file as it is now is refused by its key.
    await expectLater(
      open(LoraConfig(loraPath: text)),
      refused(text, 'Failed to create conversation'),
    );
    expect(activations, hasLength(before));
  });

  test('a create that fails while a file is gone refuses that path when a '
      'file is there again', () async {
    final good = file('good.tflite', 'vol:1:idx:0:7:size:0:3');
    expect(await open(LoraConfig(loraPath: good)), 1);
    await expectLater(
      open(
        LoraConfig(loraPath: good),
        during: () => File(good).deleteSync(),
        failure: LiteRtLmNativeException('engine.cc:9 create failed'),
      ),
      throwsA(
        isA<ArgumentError>()
            .having((e) => e.invalidValue, 'invalidValue', good)
            .having(
              (e) => '${e.message}',
              'message',
              allOf(contains('engine.cc:9'), contains('no file is there')),
            )
            .having(
              (e) => '${e.stackTrace}',
              'stack',
              contains('_throwFromCreate'),
            ),
      ),
    );
    file('good.tflite', 'vol:1:idx:0:9:size:0:3');
    await expectLater(
      open(LoraConfig(loraPath: good)),
      refused(good, 'engine.cc:9'),
    );
    expect(activations, [good]);
  });

  test('a create that fails while a file\'s directory is gone refuses that '
      'path when they are there again', () async {
    Directory('${dir.path}/sub').createSync();
    final good = file('sub/good.tflite', 'vol:1:idx:0:7:size:0:3');
    expect(await open(LoraConfig(loraPath: good)), 1);
    await expectLater(
      open(
        LoraConfig(loraPath: good),
        during: () => Directory('${dir.path}/sub').deleteSync(recursive: true),
        failure: LiteRtLmNativeException('engine.cc:9 create failed'),
      ),
      refused(good, 'no file is there'),
    );
    Directory('${dir.path}/sub').createSync();
    file('sub/good.tflite', 'vol:1:idx:0:7:size:0:3');
    await expectLater(
      open(LoraConfig(loraPath: good)),
      refused(good, 'engine.cc:9'),
    );
    expect(activations, [good]);
  });

  test(
    'a path through `..` refused while a directory on it is gone is the same '
    'place when it is there again',
    () async {
      Directory('${dir.path}/sub').createSync();
      file('up.tflite', 'vol:1:idx:0:7:size:0:3');
      final spelled = '${dir.path}/sub/../up.tflite';
      keys[spelled] = 'vol:1:idx:0:7:size:0:3';
      expect(await open(LoraConfig(loraPath: spelled)), 1);
      await expectLater(
        open(
          LoraConfig(loraPath: spelled),
          during: () => Directory('${dir.path}/sub').deleteSync(),
          failure: LiteRtLmNativeException('engine.cc:9 create failed'),
        ),
        refused(spelled, 'no file is there'),
      );
      Directory('${dir.path}/sub').createSync();
      await expectLater(
        open(LoraConfig(loraPath: spelled)),
        refused(spelled, 'engine.cc:9'),
      );
      expect(activations, [spelled]);
    },
    // Windows reads `..` by its spelling: the file is never gone there.
    skip: Platform.isWindows ? 'POSIX `..` only' : false,
  );

  test('a create that fails while neither file can be read refuses both '
      'paths', () async {
    final text = file('text.tflite', 'vol:1:idx:0:1:size:0:3');
    final audio = file('audio.tflite', 'vol:1:idx:0:2:size:0:3');
    await expectLater(
      open(
        LoraConfig(loraPath: text, audioLoraPath: audio),
        during: () => unreadable.addAll([text, audio]),
        failure: LiteRtLmNativeException('Failed to create conversation'),
      ),
      refused(text, 'could not be read'),
    );
    unreadable.clear();
    final before = activations.length;
    await expectLater(
      open(LoraConfig(loraPath: text)),
      refused(text, 'could not be read'),
    );
    await expectLater(
      open(LoraConfig(audioLoraPath: audio)),
      refused(audio, 'could not be read'),
    );
    expect(activations, hasLength(before));
  });

  test('a file that cannot be read after a successful create is refused for '
      'that call, and what the create made is discarded', () async {
    final path = file('a.tflite', 'vol:1:idx:0:1:size:0:3');
    await expectLater(
      open(LoraConfig(loraPath: path), during: () => unreadable.add(path)),
      refused(path, 'could not be read after this engine opened it'),
    );
    expect(discarded, [1]);
    unreadable.clear();
    expect(await open(LoraConfig(loraPath: path)), 2);
  });

  test('a failed activation whose file then cannot be read is still the '
      'activation\'s refusal, and refuses the path for good', () async {
    final path = file('a.tflite', 'vol:1:idx:0:1:size:0:3');
    failing.add(path);
    final read = <String>[];
    // The identity reads before the activation, then fails after it.
    guard = LoraActivationGuard(
      windows: true,
      windowsKey: (p) {
        read.add(p);
        if (read.length > 1) {
          throw FileSystemException('Cannot read', p, const OSError('', 21));
        }
        return keys[p];
      },
    );
    await expectLater(
      open(LoraConfig(loraPath: path)),
      refused(path, 'activation failed'),
    );
    failing.clear();
    keys[path] = 'vol:1:idx:0:6:size:0:3';
    await expectLater(
      open(LoraConfig(loraPath: path)),
      refused(path, 'could not be read'),
    );
    expect(activations, [path]);
  });

  test('a file whose identity cannot be read before any activation is that '
      'error, and nothing is activated', () async {
    final path = file('a.tflite', 'vol:1:idx:0:1:size:0:3');
    unreadable.add(path);
    await expectLater(
      open(LoraConfig(loraPath: path)),
      throwsA(isA<FileSystemException>()),
    );
    expect(activations, isEmpty);
    unreadable.clear();
    expect(await open(LoraConfig(loraPath: path)), isPositive);
  });

  test('a file replaced with the same size and time but another key is '
      'activated again, not trusted', () async {
    final path = file('a.tflite', 'vol:1:idx:0:1:size:0:3');
    expect(await open(LoraConfig(loraPath: path)), 1);
    keys[path] = 'vol:1:idx:0:2:size:0:3';
    expect(await open(LoraConfig(loraPath: path)), 2);
    expect(activations, [path, path]);
  });
}

/// Throws [error] from a frame of its own, so a stack can be told by it.
Never _throwFromCreate(Object error) => throw error;
