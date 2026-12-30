// #873: a model download that finished while the app was closed was downloaded
// again. background_downloader stores the final status update of a task that
// finishes while the app is dead and `resumeFromBackground()` replays it once
// per isolate, popping it as it does. These tests hold what core keeps from
// that replay and when it lets the network install reuse the file. How core
// wires it in (the stream, the task id, the startup reclaim, the registry) is
// held by background_completions_wiring_test.dart.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:background_downloader/background_downloader.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_edge_ai/src/mobile/background_completions.dart';
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_test/flutter_test.dart';

const _group = SmartDownloader.downloadGroup;
const _url = 'https://example.invalid/model.litertlm';

DownloadTask _task({
  String taskId = 'model',
  String url = _url,
  String group = _group,
}) => DownloadTask(
  taskId: taskId,
  url: url,
  filename: 'model.litertlm',
  group: group,
  updates: Updates.statusAndProgress,
);

TaskStatusUpdate _complete({
  DownloadTask? task,
  int? statusCode = 200,
  Map<String, String>? headers = const {'content-length': '2048'},
}) => TaskStatusUpdate(
  task ?? _task(),
  TaskStatus.complete,
  null,
  null,
  headers,
  statusCode,
);

/// A [BackgroundCompletions] over a broadcast stream, whose `resume` delivers
/// [replay] into it as background_downloader's group callback does — after
/// [resumeGate] completes, when one is given. `stream` is the stream it
/// listens to; `swap` makes a new one, as a configured hub does.
({
  BackgroundCompletions completions,
  List<bool> listenedAtResume,
  int Function() resumes,
  StreamController<TaskUpdate> Function() stream,
  StreamController<TaskUpdate> Function() swap,
})
_harness(
  List<TaskUpdate> replay, {
  Object? resumeError,
  Future<void>? resumeGate,
  Duration replayWaitLimit = const Duration(seconds: 30),
  Duration lookupWaitLimit = const Duration(seconds: 10),
}) {
  var updates = StreamController<TaskUpdate>.broadcast();
  final listenedAtResume = <bool>[];
  var resumes = 0;
  final completions = BackgroundCompletions(
    updates: () => updates.stream,
    resume: () async {
      resumes += 1;
      listenedAtResume.add(updates.hasListener);
      if (resumeGate != null) await resumeGate;
      if (resumeError != null) throw resumeError;
      replay.forEach(updates.add);
    },
    group: _group,
    replayWaitLimit: replayWaitLimit,
    lookupWaitLimit: lookupWaitLimit,
  );
  return (
    completions: completions,
    listenedAtResume: listenedAtResume,
    resumes: () => resumes,
    stream: () => updates,
    swap: () => updates = StreamController<TaskUpdate>.broadcast(),
  );
}

Future<bool> _inactive(String _) async => false;

/// The lines [body] prints.
Future<List<String>> _printed(Future<void> Function() body) async {
  final lines = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => lines.add(line),
    ),
  );
  return lines;
}

void main() {
  group('reconcile', () {
    test('listens before resumeFromBackground() and calls it once', () async {
      final h = _harness([_complete()]);
      expect(await h.completions.reconcile(), isTrue);
      expect(await h.completions.reconcile(), isTrue);
      await h.completions.lookUp('model', _url, isActive: _inactive);
      expect(h.resumes(), 1);
      expect(h.listenedAtResume, [isTrue]);
    });

    test(
      'keeps a replayed completion of core\'s group, with its size',
      () async {
        final h = _harness([_complete()]);
        final completion = await h.completions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        );
        expect(completion, isNotNull);
        expect(completion!.url, _url);
        expect(completion.totalBytes, 2048);
        expect(completion.statedBy, 'Content-Length');
      },
    );

    test('ignores other groups, other statuses and progress', () async {
      final h = _harness([
        _complete(
          task: _task(taskId: 'host', group: 'host_group'),
        ),
        TaskStatusUpdate(_task(taskId: 'failed'), TaskStatus.failed),
        TaskStatusUpdate(_task(taskId: 'paused'), TaskStatus.paused),
        TaskProgressUpdate(_task(taskId: 'progress'), 1.0),
      ]);
      for (final id in ['host', 'failed', 'paused', 'progress']) {
        expect(
          await h.completions.lookUp(id, _url, isActive: _inactive),
          isNull,
          reason: id,
        );
      }
    });

    test('keeps only a 200 or 206 that stated the size', () async {
      final h = _harness([
        // trackTasks(markDownloadedComplete: true): a tracked file that merely
        // exists, reported complete with no response at all.
        _complete(
          task: _task(taskId: 'tracked'),
          statusCode: null,
          headers: null,
        ),
        // Config.skipExistingFiles.
        _complete(task: _task(taskId: 'skipped'), statusCode: 304),
        _complete(
          task: _task(taskId: 'no size'),
          headers: const {},
        ),
        _complete(
          task: _task(taskId: 'zero'),
          headers: const {'content-length': '0'},
        ),
        _complete(
          task: _task(taskId: 'resumed'),
          statusCode: 206,
          headers: const {'content-range': 'bytes 1024-2047/2048'},
        ),
      ]);
      for (final id in ['tracked', 'skipped', 'no size', 'zero']) {
        expect(
          await h.completions.lookUp(id, _url, isActive: _inactive),
          isNull,
          reason: id,
        );
      }
      final resumed = await h.completions.lookUp(
        'resumed',
        _url,
        isActive: _inactive,
      );
      expect(resumed?.totalBytes, 2048);
      expect(resumed?.statedBy, 'Content-Range');
    });

    test('a failing resumeFromBackground() reports false, is no evidence, and '
        'is said in release builds', () async {
      final h = _harness([_complete()], resumeError: StateError('no plugin'));
      late bool replayed;
      final lines = await _printed(
        () async => replayed = await h.completions.reconcile(),
      );
      expect(replayed, isFalse);
      expect(lines.single, startsWith('[flutter_edge_ai] WARNING: '));
      expect(lines.single, contains('no plugin'));
      // With its stack trace.
      expect(lines.single, contains('background_completions_test.dart'));
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNull,
      );
      expect(h.resumes(), 1);
    });

    test(
      'an install before core\'s startup call triggers the replay',
      () async {
        final h = _harness([_complete()]);
        // lookUp first, as an install racing the delayed startup reclaim does.
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          isNotNull,
        );
        // The startup call then only waits.
        expect(await h.completions.reconcile(), isTrue);
        expect(h.resumes(), 1);
      },
    );
  });

  group('a replay that fails on a corrupt stored task', () {
    test('is printed with its type and message, not the stored JSON', () async {
      // A FormatException quotes what failed to parse: here a stored task with
      // core's Authorization header.
      final h = _harness(
        [],
        resumeError: const FormatException(
          'Unexpected character',
          '{"headers":{"Authorization":"Bearer secret"}}',
          12,
        ),
      );
      final lines = await _printed(() => h.completions.reconcile());
      expect(lines.single, contains('FormatException: Unexpected character'));
      expect(lines.single, isNot(contains('secret')));
    });

    test('a PlatformException: its code and message, not its details', () {
      expect(
        describeError(
          PlatformException(
            code: 'resume',
            message: 'no data',
            details: 'Bearer secret',
          ),
        ),
        'PlatformException(resume: no data)',
      );
    });
  });

  group('subscribed for the isolate', () {
    test(
      'a completion that arrives after the replay is kept: a download '
      'WorkManager restored that finishes before an install attaches',
      () async {
        final h = _harness([]);
        await h.completions.reconcile();
        h.stream().add(_complete());
        await pumpEventQueue();
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          isNotNull,
        );
      },
    );

    test('nothing of a task id core claimed in this isolate: its own download '
        'listener records it', () async {
      final h = _harness([_complete()]);
      await h.completions.reconcile();
      // Claiming drops what was kept for the id ...
      h.completions.claim('model');
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNull,
      );
      // ... and later completions for it are not kept.
      h.stream().add(_complete());
      await pumpEventQueue();
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNull,
      );
    });

    test('a released claim: later completions for the id are kept again (a '
        'reset closed the download listener while the task ran on)', () async {
      final h = _harness([]);
      await h.completions.reconcile();
      h.completions
        ..claim('model')
        ..release('model');
      h.stream().add(_complete());
      await pumpEventQueue();
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test('a completion core\'s silent callback absorbed after a reset is '
        'kept', () async {
      final h = _harness([]);
      await h.completions.reconcile();
      h.completions.keepAbsorbed(_complete());
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test(
      'a lookup does not use the completion up: an install that ends '
      'without consuming it (cancelled, failed) leaves it for the next',
      () async {
        final h = _harness([_complete()]);
        final first = await h.completions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        );
        expect(first, isNotNull);
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          same(first),
        );
      },
    );

    test('holds says whether a completion is kept for a task id, whatever '
        'its URL (the v2 sweep keeps that part)', () async {
      final h = _harness([_complete()]);
      expect(h.completions.holds('model'), isFalse, reason: 'not replayed');
      await h.completions.reconcile();
      expect(h.completions.holds('model'), isTrue);
      expect(h.completions.holds('other'), isFalse);
      h.completions.claim('model');
      expect(h.completions.holds('model'), isFalse);
    });

    test('consume drops the completion it is given', () async {
      final h = _harness([_complete()]);
      final found = await h.completions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      h.completions.consume('model', found!);
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNull,
      );
    });

    test('consume leaves a newer completion kept for the id since', () async {
      final h = _harness([_complete()]);
      final found = await h.completions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      // Another download of the path finished after the lookup.
      h.stream().add(_complete(headers: const {'content-length': '4096'}));
      await pumpEventQueue();
      h.completions.consume('model', found!);
      expect(
        (await h.completions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ))?.totalBytes,
        4096,
      );
    });

    test('consume of another id leaves this one', () async {
      final h = _harness([_complete()]);
      final found = await h.completions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      h.completions.consume('other', found!);
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        same(found),
      );
    });

    test('a claim after the lookup drops the completion, even once released: '
        'that download may have changed the file', () async {
      final h = _harness([_complete()]);
      final found = await h.completions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      expect(found, isNotNull);
      h.completions
        ..claim('model')
        ..release('model')
        // The cancelled install's consume finds nothing to drop.
        ..consume('model', found!);
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNull,
      );
    });

    test('moves to the new stream when core\'s changes', () async {
      final h = _harness([]);
      await h.completions.reconcile();
      final old = h.stream();
      h.swap();
      h.completions.streamChanged();
      expect(old.hasListener, isFalse);
      h.stream().add(_complete());
      await pumpEventQueue();
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test('stops when core releases its stream, and listens again to the next '
        'one core makes', () async {
      final h = _harness([]);
      await h.completions.reconcile();
      h.completions.streamReleased();
      expect(h.stream().hasListener, isFalse);
      h.swap();
      h.completions.ensureListening();
      h.stream().add(_complete());
      await pumpEventQueue();
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test('a closed stream is let go', () async {
      final h = _harness([]);
      await h.completions.reconcile();
      await h.stream().close();
      await pumpEventQueue();
      expect(h.completions.debugIsListening, isFalse);
    });

    test('nothing is listened to before the replay', () {
      final h = _harness([]);
      h.completions.streamChanged();
      h.completions.ensureListening();
      expect(h.stream().hasListener, isFalse);
    });

    test('an error on the stream is printed in release builds', () async {
      final h = _harness([]);
      // The listener prints in the zone it was attached in.
      final lines = await _printed(() async {
        await h.completions.reconcile();
        h.stream().addError(StateError('hub broke'));
        await pumpEventQueue();
      });
      expect(lines.single, startsWith('[flutter_edge_ai] WARNING: '));
      expect(lines.single, contains('hub broke'));
    });
  });

  group('lookUp', () {
    test(
      'a live or paused task is left to the attach/resume path, which is '
      'printed; the completion stays until that attach claims the id',
      () async {
        final h = _harness([_complete()]);
        BackgroundCompletion? found;
        final lines = await _printed(
          () async => found = await h.completions.lookUp(
            'model',
            _url,
            isActive: (_) async => true,
          ),
        );
        expect(found, isNull);
        expect(
          lines.single,
          allOf(
            startsWith('[flutter_edge_ai] download model ($_url) finished'),
            contains('live or paused'),
            endsWith('; the install attaches to it.'),
          ),
        );
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          isNotNull,
        );
        h.completions.claim('model');
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          isNull,
        );
      },
    );

    test(
      'a completion of another source under the same name is not reused',
      () async {
        // The task id comes from the path, so an earlier install of another URL
        // under this name leaves a completion with the same id.
        final h = _harness([
          _complete(task: _task(url: 'https://example.invalid/old.litertlm')),
        ]);
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          isNull,
        );
      },
    );

    test('another file told apart only by the query is not reused', () async {
      const drive = 'https://drive.example.invalid/uc';
      final h = _harness([
        _complete(task: _task(url: '$drive?id=A&export=download')),
      ]);
      expect(
        await h.completions.lookUp(
          'model',
          '$drive?id=B&export=download',
          isActive: _inactive,
        ),
        isNull,
      );
    });

    test('the same query in another order is the same file', () async {
      const drive = 'https://drive.example.invalid/uc';
      final h = _harness([
        _complete(task: _task(url: '$drive?id=A&export=download')),
      ]);
      expect(
        await h.completions.lookUp(
          'model',
          '$drive?export=download&id=A',
          isActive: _inactive,
        ),
        isNotNull,
      );
    });

    test('a refreshed signed link is the same source', () async {
      final h = _harness([
        _complete(
          task: _task(
            url:
                '$_url?X-Amz-Signature=old&X-Amz-Date=1&X-Amz-Expires=1&rev=main',
          ),
        ),
      ]);
      expect(
        await h.completions.lookUp(
          'model',
          '$_url?rev=main&X-Amz-Signature=new&X-Amz-Date=2&X-Amz-Expires=2',
          isActive: _inactive,
        ),
        isNotNull,
      );
    });

    test('a completion for another source stays, and is printed: an install '
        'of that source can still use it', () async {
      const old = 'https://example.invalid/old.litertlm';
      final h = _harness([_complete(task: _task(url: old))]);
      BackgroundCompletion? found;
      final lines = await _printed(
        () async => found = await h.completions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ),
      );
      expect(found, isNull);
      expect(
        lines.single,
        allOf(contains(old), contains('from another source'), contains(_url)),
      );
      expect(
        await h.completions.lookUp('model', old, isActive: _inactive),
        isNotNull,
      );
    });
  });

  group('the wait is bounded', () {
    test('a replay that does not answer is no evidence, and says so; the '
        'replay itself is not given up', () async {
      final gate = Completer<void>();
      final h = _harness(
        [_complete()],
        resumeGate: gate.future,
        replayWaitLimit: const Duration(milliseconds: 20),
      );
      BackgroundCompletion? completion;
      final lines = await _printed(
        () async => completion = await h.completions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ),
      );
      expect(completion, isNull);
      expect(lines.single, startsWith('[flutter_edge_ai] WARNING: '));

      // The startup reclaim still waits for the real outcome, and the
      // completion the late replay delivers is still there to take.
      var reconciled = false;
      unawaited(h.completions.reconcile().then((_) => reconciled = true));
      await pumpEventQueue();
      expect(reconciled, isFalse);
      gate.complete();
      expect(await h.completions.reconcile(), isTrue);
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
      expect(h.resumes(), 1);
    });

    test('a task lookup that does not answer is no evidence, and the '
        'completion is kept', () async {
      final h = _harness([
        _complete(),
      ], lookupWaitLimit: const Duration(milliseconds: 20));
      BackgroundCompletion? completion;
      final lines = await _printed(
        () async => completion = await h.completions.lookUp(
          'model',
          _url,
          isActive: (_) => Completer<bool>().future,
        ),
      );
      expect(completion, isNull);
      expect(lines.single, startsWith('[flutter_edge_ai] WARNING: '));
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test(
      'a task lookup that throws: thrown on, and the completion is kept',
      () async {
        final h = _harness([_complete()]);
        await expectLater(
          h.completions.lookUp(
            'model',
            _url,
            isActive: (_) async => throw PlatformException(code: 'taskForId'),
          ),
          throwsA(isA<PlatformException>()),
        );
        expect(
          await h.completions.lookUp('model', _url, isActive: _inactive),
          isNotNull,
        );
      },
    );

    test('claimed while the lookup ran: not reused, and printed before the '
        'model is downloaded in full', () async {
      final h = _harness([_complete()]);
      BackgroundCompletion? found;
      final lines = await _printed(
        () async => found = await h.completions.lookUp(
          'model',
          _url,
          isActive: (id) async {
            h.completions.claim(id);
            return false;
          },
        ),
      );
      expect(found, isNull);
      expect(
        lines.single,
        allOf(
          startsWith('[flutter_edge_ai] download model'),
          contains('while it was looked up: downloading the model'),
        ),
      );
    });

    test('cancelled while the task lookup timed out: the warning says the '
        'install was cancelled, not that the model is downloaded', () async {
      final h = _harness([
        _complete(),
      ], lookupWaitLimit: const Duration(milliseconds: 20));
      var cancelled = false;
      final lines = await _printed(
        () => h.completions.lookUp(
          'model',
          _url,
          isActive: (_) {
            cancelled = true;
            return Completer<bool>().future;
          },
          isCancelled: () => cancelled,
        ),
      );
      expect(lines.single, contains('the install was cancelled'));
      expect(lines.single, isNot(contains('downloading the model')));
    });

    test('cancelled while the replay timed out: the warning says the install '
        'was cancelled', () async {
      final gate = Completer<void>();
      final h = _harness(
        [_complete()],
        resumeGate: gate.future,
        replayWaitLimit: const Duration(milliseconds: 20),
      );
      final lines = await _printed(
        () => h.completions.lookUp(
          'model',
          _url,
          isActive: _inactive,
          isCancelled: () => true,
        ),
      );
      expect(lines.single, contains('the install was cancelled'));
      expect(lines.single, isNot(contains('downloading the model')));
      gate.complete();
    });

    test('cancelled while the lookup ran: not used, and kept for the next '
        'install', () async {
      final h = _harness([_complete()]);
      var cancelled = false;
      expect(
        await h.completions.lookUp(
          'model',
          _url,
          isActive: (_) async {
            cancelled = true;
            return false;
          },
          isCancelled: () => cancelled,
        ),
        isNull,
      );
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test('cancelled while it waited for the replay: not looked up, and kept '
        'for the next install', () async {
      final gate = Completer<void>();
      final h = _harness([_complete()], resumeGate: gate.future);
      var cancelled = false;
      final asked = <String>[];
      final take = h.completions.lookUp(
        'model',
        _url,
        isActive: (id) async {
          asked.add(id);
          return false;
        },
        isCancelled: () => cancelled,
      );
      cancelled = true;
      gate.complete();
      expect(await take, isNull);
      expect(asked, isEmpty);
      expect(
        await h.completions.lookUp('model', _url, isActive: _inactive),
        isNotNull,
      );
    });

    test('after one install gave up on the replay, later ones do not wait for '
        'it; once it answers, they use it', () {
      final lines = <String>[];
      fakeAsync((async) {
        runZoned(
          () {
            final gate = Completer<void>();
            final h = _harness([_complete()], resumeGate: gate.future);
            (bool, BackgroundCompletion?) take() {
              var done = false;
              BackgroundCompletion? completion;
              h.completions
                  .lookUp('model', _url, isActive: _inactive)
                  .then((c) => (done, completion) = (true, c));
              async.flushMicrotasks();
              return (done, completion);
            }

            // The first waits its 30 s ...
            var first = false;
            h.completions
                .lookUp('model', _url, isActive: _inactive)
                .then((_) => first = true);
            async.elapse(const Duration(seconds: 29));
            expect(first, isFalse);
            async.elapse(const Duration(seconds: 1));
            expect(first, isTrue);

            // ... the next does not wait at all ...
            expect(take(), (true, null));

            // ... and once the replay answers, its completion is used.
            gate.complete();
            async.elapse(Duration.zero);
            final (done, completion) = take();
            expect(done, isTrue);
            expect(completion, isNotNull);
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => lines.add(line),
          ),
        );
      });
      expect(lines, hasLength(2));
      expect(lines.first, contains('did not answer within 30 s'));
      expect(lines.last, contains('has still not answered'));
    });

    test('an install waits up to 30 s for the replay by default', () {
      fakeAsync((async) {
        final gate = Completer<void>();
        final updates = StreamController<TaskUpdate>.broadcast();
        // The defaults, not the harness's.
        final completions = BackgroundCompletions(
          updates: () => updates.stream,
          resume: () async {
            await gate.future;
            updates.add(_complete());
          },
          group: _group,
        );
        BackgroundCompletion? completion;
        var done = false;
        completions
            .lookUp('model', _url, isActive: _inactive)
            .then((c) => (completion, done) = (c, true));
        async.elapse(const Duration(seconds: 29));
        expect(done, isFalse);
        gate.complete();
        async.flushMicrotasks();
        async.elapse(Duration.zero);
        expect(done, isTrue);
        expect(completion, isNotNull);
      });
    });
  });

  group('statedTotalOf', () {
    test('200: X-Linked-Size, then Content-Length, any letter case', () {
      expect(statedTotalOf(200, {'Content-Length': '10'}), (
        bytes: 10,
        header: 'Content-Length',
      ));
      expect(
        statedTotalOf(200, {'x-linked-size': '99', 'content-length': '10'}),
        (bytes: 99, header: 'X-Linked-Size'),
      );
      expect(statedTotalOf(200, {'X-LINKED-SIZE': ' 7 '})?.bytes, 7);
    });

    test('206: the total of Content-Range', () {
      expect(statedTotalOf(206, {'content-range': 'bytes 100-199/2048'}), (
        bytes: 2048,
        header: 'Content-Range',
      ));
      expect(statedTotalOf(206, {'Content-Range': 'bytes 0-0/*'}), isNull);
      expect(statedTotalOf(206, {'content-length': '100'}), isNull);
    });

    test('nothing usable is null', () {
      expect(statedTotalOf(200, null), isNull);
      expect(statedTotalOf(200, const {}), isNull);
      expect(statedTotalOf(200, {'content-length': 'lots'}), isNull);
      expect(statedTotalOf(200, {'content-length': '-1'}), isNull);
      expect(statedTotalOf(200, {'content-length': '0'}), isNull);
      expect(statedTotalOf(206, {'content-range': 'bytes */0'}), isNull);
      expect(statedTotalOf(null, {'content-length': '10'}), isNull);
      expect(statedTotalOf(304, {'content-length': '10'}), isNull);
    });
  });

  // The follow-up to #873: a completion kept for the next install outlives
  // the isolate, through the store install storage v2 keeps its manifests in.
  group('kept in the store', () {
    late Directory temp;
    late File part;
    late InMemoryInstallStateStore store;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('fea_bgc_store_');
      part = File('${temp.path}/model.litertlm.part')
        ..writeAsBytesSync(Uint8List(2048));
      store = InMemoryInstallStateStore();
    });

    tearDown(() => temp.delete(recursive: true));

    /// An isolate's completions over [store]: `resume` delivers [replay],
    /// and every task's part is [part]. The store is attached, as core's
    /// wiring does, unless [given] (then passed to the constructor).
    BackgroundCompletions run(List<TaskUpdate> replay, {bool given = false}) {
      final updates = StreamController<TaskUpdate>.broadcast();
      final completions = BackgroundCompletions(
        updates: () => updates.stream,
        resume: () async => replay.forEach(updates.add),
        group: _group,
        store: given ? store : null,
        partPathOf: (_) async => part.path,
      );
      if (!given) completions.attachStore(store);
      return completions;
    }

    /// The first start after the download finished: the replay is kept and
    /// written, then the app dies before the install.
    Future<void> firstStart([List<TaskUpdate>? replay]) async {
      final first = run(replay ?? [_complete()], given: true);
      expect(await first.reconcile(), isTrue);
      await first.debugStoreSettled;
    }

    test('a kept completion survives the isolate: the next start restores '
        'it before it answers, and lookUp hands it out', () async {
      await firstStart();
      expect(store.snapshot.keys, ['bgc_model']);

      final second = run(const []);
      expect(await second.reconcile(), isTrue);
      expect(second.holds('model'), isTrue);
      final completion = await second.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      expect(completion, isNotNull);
      expect(completion!.totalBytes, 2048);
      expect(completion.statedBy, 'Content-Length');
    });

    test('the store holds the source key, never a signature; a refreshed '
        'signed link still matches, another file does not', () async {
      const signed =
          'https://bucket.s3.amazonaws.com/model.litertlm'
          '?X-Amz-Signature=old&X-Amz-Date=20261229T000000Z&v=2';
      await firstStart([_complete(task: _task(url: signed))]);
      expect(store.snapshot['bgc_model'], isNot(contains('X-Amz')));

      final second = run(const []);
      expect(
        await second.lookUp(
          'model',
          'https://bucket.s3.amazonaws.com/model.litertlm'
              '?v=2&X-Amz-Signature=new&X-Amz-Date=20261230T000000Z',
          isActive: _inactive,
        ),
        isNotNull,
      );
      expect(
        await second.lookUp(
          'model',
          'https://bucket.s3.amazonaws.com/model.litertlm?v=3',
          isActive: _inactive,
        ),
        isNull,
      );
    });

    test('consume removes the entry', () async {
      await firstStart();
      final second = run(const []);
      final completion = await second.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      second.consume('model', completion!);
      await second.debugStoreSettled;
      expect(store.snapshot, isEmpty);
      final third = run(const []);
      expect(await third.reconcile(), isTrue);
      expect(third.holds('model'), isFalse);
    });

    test('claim removes the entry, kept in this isolate or restored', () async {
      final first = run([_complete()], given: true);
      await first.reconcile();
      first.claim('model');
      await first.debugStoreSettled;
      expect(store.snapshot, isEmpty);

      await firstStart();
      final second = run(const []);
      await second.reconcile();
      second.claim('model');
      await second.debugStoreSettled;
      expect(store.snapshot, isEmpty);
    });

    test('an id claimed before the restore is not restored, and its entry '
        'goes', () async {
      await firstStart();
      final second = run(const [])..claim('model');
      await second.reconcile();
      await second.debugStoreSettled;
      expect(second.holds('model'), isFalse);
      expect(store.snapshot, isEmpty);
    });

    test('a part gone, or of another size or modification time, is not '
        'restored, and its entry goes', () async {
      for (final change in <void Function()>[
        () => part.deleteSync(),
        () => part.writeAsBytesSync(Uint8List(1), mode: FileMode.append),
        () => part.setLastModifiedSync(
          part.lastModifiedSync().subtract(const Duration(minutes: 1)),
        ),
      ]) {
        if (!part.existsSync()) part.writeAsBytesSync(Uint8List(2048));
        await firstStart();
        change();
        final second = run(const []);
        expect(await second.reconcile(), isTrue);
        await second.debugStoreSettled;
        expect(second.holds('model'), isFalse);
        expect(store.snapshot, isEmpty);
      }
    });

    test('an entry this release cannot read goes', () async {
      await store.put('bgc_model', '{"v":2}');
      await store.put('bgc_other', 'not json');
      final second = run(const []);
      await second.reconcile();
      await second.debugStoreSettled;
      expect(second.holds('model'), isFalse);
      expect(store.snapshot, isEmpty);
    });

    test('a completion the replay delivers wins over the stored one for the '
        'same id', () async {
      await firstStart();
      final second = run([
        _complete(headers: const {'content-length': '4096'}),
      ]);
      await second.reconcile();
      await second.debugStoreSettled;
      final completion = await second.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      expect(completion!.totalBytes, 4096);
    });

    test('a store that fails to write keeps the completion for this run, '
        'and says so', () async {
      final updates = StreamController<TaskUpdate>.broadcast();
      final completions = BackgroundCompletions(
        updates: () => updates.stream,
        resume: () async => updates.add(_complete()),
        group: _group,
        store: _FailingStore(),
        partPathOf: (_) async => part.path,
      );
      final lines = await _printed(() async {
        await completions.reconcile();
        await completions.debugStoreSettled;
      });
      expect(completions.holds('model'), isTrue);
      expect(lines, [contains('kept for this run only')]);
    });

    test('a completion kept, or an id claimed, while the restore checks the '
        'part is not overwritten by the stored entry', () async {
      for (final claim in [true, false]) {
        await firstStart();
        final updates = StreamController<TaskUpdate>.broadcast();
        final checking = Completer<void>();
        final checked = Completer<void>();
        await IOOverrides.runZoned(
          () async {
            final second = BackgroundCompletions(
              updates: () => updates.stream,
              resume: () async {},
              group: _group,
              store: store,
              partPathOf: (_) async => part.path,
            );
            final answered = second.reconcile();
            await checking.future;
            if (claim) {
              second.claim('model');
            } else {
              updates.add(_complete(headers: const {'content-length': '4096'}));
              await Future<void>.delayed(Duration.zero);
            }
            checked.complete();
            expect(await answered, isTrue);
            await second.debugStoreSettled;
            if (claim) {
              expect(second.holds('model'), isFalse);
              expect(store.snapshot, isEmpty);
            } else {
              final completion = await second.lookUp(
                'model',
                _url,
                isActive: _inactive,
              );
              expect(completion!.totalBytes, 4096);
            }
          },
          // Holds the restore inside its await on the part's stat.
          stat: (path) async {
            if (!checking.isCompleted) checking.complete();
            await checked.future;
            return Zone.root.run(() => FileStat.stat(path));
          },
        );
        await store.remove('bgc_model');
      }
    });

    test('a store that cannot be read answers like a failed replay: the '
        'startup sweep does not run', () async {
      final updates = StreamController<TaskUpdate>.broadcast();
      final completions = BackgroundCompletions(
        updates: () => updates.stream,
        resume: () async {},
        group: _group,
        store: _UnreadableStore(),
        partPathOf: (_) async => part.path,
      );
      final lines = await _printed(() async {
        expect(await completions.reconcile(), isFalse);
      });
      expect(lines, [contains('cleanup of partial downloads is skipped')]);
    });
  });
}

final class _UnreadableStore implements InstallStateStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<Map<String, String>> readPrefix(String prefix) async =>
      throw const FileSystemException('unreadable');

  @override
  Future<void> put(String key, String value) async {}

  @override
  Future<void> remove(String key) async {}
}

final class _FailingStore implements InstallStateStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<Map<String, String>> readPrefix(String prefix) async => const {};

  @override
  Future<void> put(String key, String value) async =>
      throw InstallStateWriteException(key, 'refused');

  @override
  Future<void> remove(String key) async {}
}
