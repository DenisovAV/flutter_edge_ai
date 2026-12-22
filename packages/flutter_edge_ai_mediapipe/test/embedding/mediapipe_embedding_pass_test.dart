// The pass over a fake task and a fake staging: the probe, the vector checks,
// the sticky failure and its recreation, and what is released on a throw.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_mediapipe/src/embedding/image_staging.dart';
import 'package:flutter_edge_ai_mediapipe/src/embedding/mediapipe_embedding_pass.dart';
import 'package:flutter_edge_ai_mediapipe/src/embedding/platform_io.dart';
import 'package:flutter_edge_ai_mediapipe/src/embedding/vision_task.dart';
import 'package:flutter_test/flutter_test.dart';

/// A 1x1 PNG header is enough: the sniffer reads the signature.
final _png = Uint8List.fromList([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0,
  0,
  0,
  0,
]);
final _jpeg = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 0, 0, 0, 0]);

final class _FakeTask implements VisionEmbedTask {
  _FakeTask(this.script);

  /// One entry per call: a vector list, or a throwable.
  final List<Object> script;
  final locations = <String>[];
  var disposed = 0;

  @override
  Future<List<List<double>>> embedFile(String location) async {
    locations.add(location);
    final next = script.removeAt(0);
    if (next is List<List<double>>) return next;
    throw next;
  }

  @override
  Future<void> dispose() async => disposed++;
}

final class _FakeStaging implements ImageStaging {
  final staged = <(int, String)>[];
  var open = 0;

  @override
  Future<T> withLocation<T>(
    Uint8List bytes,
    String extension,
    Future<T> Function(String location) use,
  ) async {
    staged.add((bytes.length, extension));
    open++;
    try {
      return await use('loc-${staged.length}.$extension');
    } finally {
      open--;
    }
  }
}

/// Fails like a full disk before the task is reached, when [error] gives one.
final class _ScriptedStaging implements ImageStaging {
  _ScriptedStaging(this.inner, this.error);

  final ImageStaging inner;
  final Object? Function() error;

  @override
  Future<T> withLocation<T>(
    Uint8List bytes,
    String extension,
    Future<T> Function(String location) use,
  ) async {
    if (error() case final e?) throw e;
    return inner.withLocation(bytes, extension, use);
  }
}

List<List<double>> _vec(List<double> v) => [v];

void main() {
  late _FakeStaging staging;
  late List<_FakeTask> opened;
  late List<List<Object>> scripts;

  MediaPipeEmbeddingPass pass({Object? openError}) => MediaPipeEmbeddingPass(
    modelPath: '/m.tflite',
    staging: staging,
    openTask: (path) async {
      expect(path, '/m.tflite');
      if (openError != null && opened.isNotEmpty) throw openError;
      final task = _FakeTask(scripts.removeAt(0));
      opened.add(task);
      return task;
    },
  );

  setUp(() {
    staging = _FakeStaging();
    opened = [];
    scripts = [];
  });

  test(
    'load embeds one probe image and reports an image-only embedder',
    () async {
      scripts.add([
        _vec([0.6, 0.8]),
      ]);
      final info = await pass().load();
      expect(info.dimension, 2);
      expect(info.modalities, {EmbeddingModality.image});
      expect(info.imageFormats, {
        EncodedMediaFormat.jpeg,
        EncodedMediaFormat.png,
      });
      expect(info.maxInputTokens, isNull);
      expect(info.combinedInputs, isFalse);
      expect(info.activeBackend, PreferredBackend.cpu);
      expect(staging.staged.single.$2, 'png');
      expect(staging.open, 0);
    },
  );

  group('a vector that must not reach an index', () {
    for (final (label, bad) in [
      ('all zeros', [0.0, 0.0]),
      ('NaN', [double.nan, 1.0]),
      ('infinite', [double.infinity, 1.0]),
    ]) {
      test('$label at the load probe is a load failure', () async {
        scripts.add([_vec(bad)]);
        await expectLater(
          pass().load(),
          throwsA(isA<EmbeddingLoadException>()),
        );
      });

      test(
        '$label on a call is an engine failure, the task stays usable',
        () async {
          scripts.add([
            _vec([0.6, 0.8]),
            _vec(bad),
            _vec([0.8, 0.6]),
          ]);
          final p = pass();
          await p.load();
          await expectLater(
            p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
            throwsA(isA<EmbeddingEngineException>()),
          );
          final v = await p.embed(
            EmbeddingInput.image(_png),
            TaskType.sentenceSimilarity,
          );
          expect(v, [0.8, 0.6]);
          expect(
            opened,
            hasLength(1),
            reason: 'not a Google failure: no recreate',
          );
        },
      );
    }

    test('two heads, and a wrong length, are engine failures', () async {
      scripts.add([
        _vec([0.6, 0.8]),
        [
          [0.6, 0.8],
          [0.6, 0.8],
        ],
        _vec([1.0, 0.0, 0.0]),
      ]);
      final p = pass();
      await p.load();
      for (var i = 0; i < 2; i++) {
        await expectLater(
          p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
          throwsA(isA<EmbeddingEngineException>()),
        );
      }
    });
  });

  test(
    'embed stages the bytes with the sniffed extension and releases them',
    () async {
      scripts.add([
        _vec([0.6, 0.8]),
        _vec([0.0, 1.0]),
        _vec([1.0, 0.0]),
      ]);
      final p = pass();
      await p.load();
      final a = await p.embed(
        EmbeddingInput.image(_png),
        TaskType.retrievalQuery,
      );
      final b = await p.embed(
        EmbeddingInput.image(_jpeg),
        TaskType.retrievalQuery,
      );
      expect(a, [0.0, 1.0]);
      expect(b, [1.0, 0.0]);
      expect(staging.staged.map((s) => s.$2), ['png', 'png', 'jpeg']);
      expect(opened.single.locations.last, 'loc-3.jpeg');
      expect(staging.open, 0);
    },
  );

  test(
    'a Google failure surfaces, then the task is recreated before the next call',
    () async {
      scripts.add([
        _vec([0.6, 0.8]),
        const VisionTaskFailure('graph failed', statusCode: 3),
      ]);
      scripts.add([
        _vec([0.0, 1.0]),
      ]);
      final p = pass();
      await p.load();
      await expectLater(
        p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
        throwsA(
          isA<EmbeddingEngineException>()
              .having((e) => e.nativeCode, 'nativeCode', 3)
              .having((e) => e.message, 'message', 'graph failed')
              .having((e) => e.engine, 'engine', 'MediaPipe'),
        ),
      );
      expect(opened, hasLength(1));
      final v = await p.embed(
        EmbeddingInput.image(_png),
        TaskType.sentenceSimilarity,
      );
      expect(v, [0.0, 1.0]);
      expect(opened, hasLength(2));
      expect(opened.first.disposed, 1, reason: 'the failed task is closed');
      expect(
        staging.open,
        0,
        reason: 'the staged image was released on the throw',
      );
    },
  );

  test('a failed recreation is a load failure, and keeps failing', () async {
    scripts.add([
      _vec([0.6, 0.8]),
      const VisionTaskFailure('graph failed'),
    ]);
    final p = pass(openError: const VisionTaskFailure('cannot open'));
    await p.load();
    await expectLater(
      p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
      throwsA(isA<EmbeddingEngineException>()),
    );
    await expectLater(
      p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
      throwsA(isA<EmbeddingLoadException>()),
    );
  });

  test('a failing model open is a load failure naming the engine', () async {
    final p = MediaPipeEmbeddingPass(
      modelPath: '/m.tflite',
      staging: staging,
      openTask: (_) async =>
          throw const VisionTaskFailure('bad model', statusCode: 13),
    );
    await expectLater(
      p.load(),
      throwsA(
        isA<EmbeddingLoadException>()
            .having((e) => e.engine, 'engine', 'MediaPipe')
            .having((e) => e.nativeCode, 'nativeCode', 13),
      ),
    );
    await p.close();
  });

  test(
    'close disposes once, is idempotent and closes a pass that never loaded',
    () async {
      await pass().close();
      scripts.add([
        _vec([0.6, 0.8]),
      ]);
      final p = pass();
      await p.load();
      await p.close();
      await p.close();
      expect(opened.single.disposed, 1);
      await expectLater(
        p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
        throwsA(isA<EmbeddingEngineException>()),
      );
    },
  );

  test('a non-Google error at the load probe is a load failure', () async {
    scripts.add([StateError('native bridge died')]);
    await expectLater(
      pass().load(),
      throwsA(
        isA<EmbeddingLoadException>().having(
          (e) => e.cause,
          'cause',
          isA<StateError>(),
        ),
      ),
    );
  });

  test('a non-Google error from the task is an engine failure that marks the '
      'task failed', () async {
    scripts.add([
      _vec([0.6, 0.8]),
      StateError('native bridge died'),
    ]);
    scripts.add([
      _vec([0.0, 1.0]),
    ]);
    final p = pass();
    await p.load();
    await expectLater(
      p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
      throwsA(
        isA<EmbeddingEngineException>()
            .having((e) => e.engine, 'engine', 'MediaPipe')
            .having((e) => e.cause, 'cause', isA<StateError>()),
      ),
    );
    await p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity);
    expect(
      opened,
      hasLength(2),
      reason: 'recreated, as after a Google failure',
    );
  });

  test('a staging I/O error is not an engine failure and does not mark the '
      'task failed', () async {
    scripts.add([
      _vec([0.6, 0.8]),
      _vec([0.0, 1.0]),
    ]);
    final ioError = FileSystemException('disk full');
    var stagingFails = false;
    final p = MediaPipeEmbeddingPass(
      modelPath: '/m.tflite',
      staging: _ScriptedStaging(staging, () => stagingFails ? ioError : null),
      openTask: (_) async {
        final task = _FakeTask(scripts.removeAt(0));
        opened.add(task);
        return task;
      },
    );
    await p.load();
    stagingFails = true;
    await expectLater(
      p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
      throwsA(same(ioError)),
    );
    stagingFails = false;
    await p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity);
    expect(opened, hasLength(1), reason: 'the task was never failed');
  });

  test('a close during the recreation disposes the new task and fails the '
      'call', () async {
    scripts.add([
      _vec([0.6, 0.8]),
      const VisionTaskFailure('graph failed'),
    ]);
    final reopen = Completer<VisionEmbedTask>();
    final second = _FakeTask([]);
    var opens = 0;
    final p = MediaPipeEmbeddingPass(
      modelPath: '/m.tflite',
      staging: staging,
      openTask: (_) {
        if (opens++ == 0) {
          final task = _FakeTask(scripts.removeAt(0));
          opened.add(task);
          return Future.value(task);
        }
        return reopen.future;
      },
    );
    await p.load();
    await expectLater(
      p.embed(EmbeddingInput.image(_png), TaskType.sentenceSimilarity),
      throwsA(isA<EmbeddingEngineException>()),
    );
    final call = p.embed(
      EmbeddingInput.image(_png),
      TaskType.sentenceSimilarity,
    );
    final outcome = expectLater(call, throwsA(isA<EmbeddingEngineException>()));
    await Future<void>.delayed(Duration.zero);
    await p.close();
    reopen.complete(second);
    await outcome;
    expect(second.disposed, 1, reason: 'the task opened after close is freed');
  });

  test(
    'the real staging deletes its temporary directory when use throws',
    () async {
      Set<String> stagedDirs() => {
        for (final e in Directory.systemTemp.listSync())
          if (e.path.split('/').last.startsWith('fea_mp_img_')) e.path,
      };
      final before = stagedDirs();
      String? seen;
      await expectLater(
        const PlatformImageStaging().withLocation(_png, 'png', (
          location,
        ) async {
          seen = location;
          expect(File(location).existsSync(), isTrue);
          throw StateError('use failed');
        }),
        throwsStateError,
      );
      expect(File(seen!).existsSync(), isFalse);
      expect(stagedDirs(), before);
    },
  );
}
