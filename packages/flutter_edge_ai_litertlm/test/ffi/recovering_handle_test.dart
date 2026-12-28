import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

/// A conversation that answers with scripted text chunks, one turn at a time,
/// and can be held open mid-turn so a test can stop it there.
class _Conversation implements ConversationHandle {
  _Conversation(this.name, {this.seed});

  final String name;

  /// The `messages_json` this conversation was opened with.
  final String? seed;

  final sent = <String>[];
  var cancels = 0;
  var closed = false;

  /// When set, the next turn emits its first chunk and then waits on this
  /// until the test completes it — a generation in flight.
  Completer<void>? hold;

  /// When set, the next turn fails with it after its first chunk.
  Object? failWith;

  /// When set, the next held turn produces nothing before its gate opens.
  bool silent = false;

  /// When set, a stopped turn ends with this error instead of cleanly.
  Object? errorAfterStop;

  /// When set, the next turn yields these chunks before its first one.
  List<String>? lead;

  Stream<String> _reply(String input) {
    sent.add(input);
    final cancelsBefore = cancels;
    final controller = StreamController<String>();
    controller.onListen = () async {
      final leading = lead;
      lead = null;
      for (final chunk in leading ?? const <String>[]) {
        controller.add(chunk);
      }
      final quiet = silent;
      silent = false;
      if (!quiet) controller.add('Hello');
      final gate = hold;
      hold = null;
      if (gate != null) await gate.future;
      // Like native: a cancelled generation ends without another chunk.
      if (cancels > cancelsBefore) {
        final late = errorAfterStop;
        errorAfterStop = null;
        if (late != null) controller.addError(late);
        await controller.close();
        return;
      }
      final error = failWith;
      failWith = null;
      if (error != null) {
        controller.addError(error);
      } else {
        controller.add(' there.');
      }
      await controller.close();
    };
    // Like the native stream: a consumer that abandons a running turn cancels
    // the generation.
    controller.onCancel = () {
      if (!controller.isClosed) cancels++;
    };
    return controller.stream;
  }

  @override
  Future<int?> tokenCount(String text) async => null;

  @override
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => _reply(text);

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) => _reply(_userText(messageJson) ?? messageJson);

  @override
  void cancelGeneration() => cancels++;

  /// What [rewindStoppedTurn] answers: a [StoppedTurnRewind], or anything else
  /// to throw. Unsupported by default, like a libLiteRtLm without the rewind.
  Object rewindOutcome = StoppedTurnRewind.unsupported;

  /// The partial replies [rewindStoppedTurn] was given.
  final rewinds = <Map<String, Object?>?>[];

  /// When set, a rewind waits on it — a native prefill in flight.
  Completer<void>? rewindGate;

  @override
  Future<StoppedTurnRewind> rewindStoppedTurn(
    Map<String, Object?>? partialReply,
  ) async {
    rewinds.add(partialReply);
    await rewindGate?.future;
    final outcome = rewindOutcome;
    if (outcome is StoppedTurnRewind) return outcome;
    throw outcome;
  }

  @override
  BenchmarkInfo getSessionMetrics() => BenchmarkInfo();

  @override
  NativeBenchmark? getNativeBenchmark() => null;

  /// How native's last send ended, as the handle would read it.
  NativeLastTurnEnd? turnEnd;

  @override
  NativeLastTurnEnd? get lastTurnEnd => turnEnd;

  /// The status code native's last send ended with.
  int? turnCode;

  @override
  int? get lastTurnCode => turnCode;

  /// Like the native handle: closing cancels a turn that still runs.
  @override
  Future<void> close() async {
    closed = true;
    cancels++;
  }
}

/// The text of a role-user message, which [_Conversation.sent] records in
/// place of the message; null for any other message (a tool result).
String? _userText(String messageJson) {
  final message = jsonDecode(messageJson) as Map<String, Object?>;
  if (message['role'] != 'user') return null;
  for (final part in message['content'] as List<Object?>) {
    if (part case {'type': 'text', 'text': final String text}) return text;
  }
  return null;
}

/// A user turn of [text] and its media, sent as the live paths send one: a
/// message through [ConversationHandle.chatRawMessage], its raw chunks read
/// as text.
extension on ConversationHandle {
  Stream<String> sendText(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
  }) => chatRawMessage(
    LiteRtLmFfiClient.buildMessageJson(
      text,
      imagesBytes: imageBytes,
      audioBytes: audioBytes,
    ),
  ).map(LiteRtLmFfiClient.extractTextFromResponse);
}

void main() {
  late _Conversation first;
  late List<_Conversation> reopened;
  late RecoveringConversationHandle handle;

  /// When set, a rebuild waits on it before the new conversation exists — a
  /// native create in flight.
  Completer<void>? reopenGate;

  setUp(() {
    first = _Conversation('first');
    reopened = [];
    reopenGate = null;
    handle = RecoveringConversationHandle(
      first,
      toolCallsOf: nativeToolCalls,
      reopen: (messagesJson) async {
        await reopenGate?.future;
        final c = _Conversation(
          'rebuilt ${reopened.length}',
          seed: messagesJson,
        );
        reopened.add(c);
        return c;
      },
    );
  });

  /// Runs one turn and stops it after its first chunk.
  Future<String> stopMidTurn(String text, _Conversation live) async {
    final gate = live.hold = Completer<void>();
    final out = StringBuffer();
    await for (final chunk in handle.sendText(text)) {
      out.write(chunk);
      if (!gate.isCompleted) {
        handle.cancelGeneration();
        gate.complete();
      }
    }
    return out.toString();
  }

  test('turns run on the same conversation while nothing is stopped', () async {
    expect(await handle.sendText('one').join(), 'Hello there.');
    expect(await handle.sendText('two').join(), 'Hello there.');
    // Dart cancels a subscription on `done`; a cancel after a finished turn
    // is not a stop.
    handle.cancelGeneration();
    expect(await handle.sendText('three').join(), 'Hello there.');
    expect(first.sent, ['one', 'two', 'three']);
    expect(reopened, isEmpty);
  });

  test('the turn after a stop runs on a rebuilt conversation that '
      'replays the history, partial reply included', () async {
    expect(await handle.sendText('one').join(), 'Hello there.');
    await stopMidTurn('two', first);

    expect(await handle.sendText('three').join(), 'Hello there.');
    expect(first.closed, isTrue, reason: 'one live conversation per engine');
    expect(reopened, hasLength(1));
    expect(reopened.single.sent, ['three']);

    final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
    String textOf(Map<String, dynamic> m) =>
        (m['content'] as List).single['text'] as String;
    expect(
      [for (final m in seed) m['role']],
      ['user', 'assistant', 'user', 'assistant'],
    );
    expect(textOf(seed[2] as Map<String, dynamic>), 'two');
    // The stopped turn's reply is what the model had written when stopped.
    expect(textOf(seed[3] as Map<String, dynamic>), 'Hello');
  });

  test('a tool-call reader that throws neither jams the stopped turn nor '
      'the next one: the reply is replayed as its text', () async {
    final throwing = RecoveringConversationHandle(
      first,
      toolCallsOf: (_) => throw StateError('bad reader'),
      reopen: (messagesJson) async {
        final c = _Conversation('rebuilt', seed: messagesJson);
        reopened.add(c);
        return c;
      },
    );
    final gate = first.hold = Completer<void>();
    await for (final _ in throwing.sendText('two')) {
      if (!gate.isCompleted) {
        throwing.cancelGeneration();
        gate.complete();
      }
    }

    expect(
      await throwing
          .sendText('three')
          .join()
          .timeout(const Duration(seconds: 5)),
      'Hello there.',
    );
    final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
    expect(seed.last, {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'Hello'},
      ],
    });
  });

  test(
    'a rebuild is logged under the tag the device suites filter on',
    () async {
      // open_sessions_native_test, litertlm_stop_rewind_test and
      // litertlm_open_sessions_test keep only `[FfiInferenceModel]` lines to
      // count rewinds and rebuilds; another tag makes their checks vacuous.
      final logged = <String>[];
      runtimeLogSink = (message, {verbose = false}) => logged.add(message);
      addTearDown(resetRuntimeLogSink);
      expect(await handle.sendText('one').join(), 'Hello there.');
      await stopMidTurn('two', first);
      expect(await handle.sendText('three').join(), 'Hello there.');
      expect(
        logged.where((m) => m.startsWith('[FfiInferenceModel] rebuilt')),
        hasLength(1),
      );
    },
  );

  test('a rebuilt conversation is kept until the next stop', () async {
    await stopMidTurn('one', first);
    await handle.sendText('two').join();
    await handle.sendText('three').join();
    expect(reopened, hasLength(1));
    expect(reopened.single.sent, ['two', 'three']);
  });

  test('abandoning the stream mid-turn counts as a stop', () async {
    final gate = first.hold = Completer<void>();
    final sub = handle.sendText('one').listen(null);
    await pumpEventQueue();
    // Cancelling waits for the generator to reach its `finally`, and it is
    // parked on the gate — so open the gate without awaiting the cancel first.
    final cancelled = sub.cancel();
    gate.complete();
    await cancelled;

    await handle.sendText('two').join();
    expect(reopened, hasLength(1));
  });

  /// The user messages a rebuild of [c] replayed.
  List<Object?> seededUsers(_Conversation c) => [
    for (final m in jsonDecode(c.seed ?? '[]') as List<dynamic>)
      if ((m as Map)['role'] == 'user')
        ((m['content'] as List).single as Map)['text'],
  ];

  test('a failed turn is taken back (decision W): the next turn runs on a '
      'conversation rebuilt without it', () async {
    expect(await handle.sendText('zero').join(), 'Hello there.');
    first.failWith = StateError('native error');
    await expectLater(handle.sendText('one').join(), throwsStateError);
    await handle.sendText('two').join();
    expect(first.closed, isTrue);
    expect(seededUsers(reopened.single), ['zero']);
    expect(reopened.single.sent, ['two']);
  });

  test('a turn stopped before it produced anything is rewound out, nothing '
      'put back, and is not in the history (Rule A)', () async {
    first.rewindOutcome = StoppedTurnRewind.rewound;
    expect(await handle.sendText('zero').join(), 'Hello there.');
    final gate = first.hold = Completer<void>();
    first.silent = true;
    final pending = handle.sendText('one').join();
    await pumpEventQueue();
    handle.cancelGeneration();
    gate.complete();
    expect(await pending, isEmpty);
    await handle.sendText('two').join();
    expect(first.rewinds, [null], reason: 'taken out, nothing put back');
    expect(reopened, isEmpty);
    // A later rebuild replays the history: the stopped turn is not in it.
    first.rewindOutcome = StoppedTurnRewind.unsupported;
    await stopMidTurn('three', first);
    await handle.sendText('four').join();
    expect(seededUsers(reopened.single), ['zero', 'two', 'three']);
  });

  test('a turn stopped before anything that native had ended by itself is '
      'rebuilt without it', () async {
    first.rewindOutcome = StoppedTurnRewind.notCancelled;
    final gate = first.hold = Completer<void>();
    first.silent = true;
    final pending = handle.sendText('one').join();
    await pumpEventQueue();
    handle.cancelGeneration();
    gate.complete();
    await pending;
    await handle.sendText('two').join();
    expect(seededUsers(reopened.single), isEmpty);
  });

  test(
    'tool results sent after a stop go to the rebuilt conversation',
    () async {
      await stopMidTurn('one', first);
      const toolResult = '{"role":"tool","content":[]}';
      await handle.chatRawMessage(toolResult).join();
      expect(reopened.single.sent, [toolResult]);
    },
  );

  test('a turn started before the stopped one has wound down still '
      'replays it', () async {
    // VoiceSession can do this: after a bounded drain it detaches the
    // stopped stream and starts the next turn while that stream is still
    // finishing.
    final gate = first.hold = Completer<void>();
    final stopped = handle.sendText('one').join();
    await pumpEventQueue();
    handle.cancelGeneration();

    final next = handle.sendText('two').join();
    await pumpEventQueue();
    gate.complete();
    await stopped;
    await next;

    final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
    expect(
      [for (final m in seed) (m['content'] as List).single['text']],
      ['one', 'Hello'],
      reason: 'the stopped exchange must be in the replayed history',
    );
  });

  test('a stop that lands while the conversation is being rebuilt stops '
      'the turn before it reaches the model', () async {
    await stopMidTurn('one', first);

    final gate = reopenGate = Completer<void>();
    final pending = handle.sendText('two').join();
    await pumpEventQueue();
    handle.cancelGeneration();
    gate.complete();

    expect(await pending, isEmpty);
    expect(reopened.single.sent, isEmpty, reason: 'nothing was sent');
    // Nothing was generated on the new conversation, so nothing damaged it:
    // the next turn runs there without another rebuild.
    expect(await handle.sendText('three').join(), 'Hello there.');
    expect(reopened, hasLength(1));
    expect(reopened.single.sent, ['three']);
  });

  test('a stopped turn whose stream is paused, not cancelled, does not '
      'block the next turn forever', () async {
    handle = RecoveringConversationHandle(
      first,
      toolCallsOf: nativeToolCalls,
      reopen: (messagesJson) async {
        final c = _Conversation('rebuilt', seed: messagesJson);
        reopened.add(c);
        return c;
      },
      windDownTimeout: const Duration(milliseconds: 100),
    );
    // Paused before its first chunk is delivered, so the turn is parked on
    // that `yield` and cannot reach its `finally` until someone resumes it.
    final sub = handle.sendText('one').listen(null)..pause();
    await pumpEventQueue();
    handle.cancelGeneration();

    final next = await handle
        .sendText('two')
        .join()
        .timeout(const Duration(seconds: 10), onTimeout: () => 'TIMED OUT');
    expect(next, 'Hello there.');
    // The stopped turn never recorded itself, so it counts as damaging: the
    // next turn ran on a rebuilt conversation, not on the stopped one.
    expect(reopened, hasLength(1));
    expect(reopened.single.sent, ['two']);
    await sub.cancel();
  });

  test('a stopped turn that winds down after the next one took over writes '
      'nothing: the history a rebuild replays keeps its order', () async {
    handle = RecoveringConversationHandle(
      first,
      toolCallsOf: nativeToolCalls,
      reopen: (messagesJson) async {
        final c = _Conversation(
          'rebuilt ${reopened.length}',
          seed: messagesJson,
        );
        reopened.add(c);
        return c;
      },
      windDownTimeout: const Duration(milliseconds: 100),
    );
    final sub = handle.sendText('one').listen(null)..pause();
    await pumpEventQueue();
    handle.cancelGeneration();
    expect(await handle.sendText('two').join(), 'Hello there.');
    // The stopped turn ends only now, long after 'two' took over.
    sub.resume();
    await pumpEventQueue();
    await stopMidTurn('three', reopened.single);
    await handle.sendText('four').join();
    final seed = reopened.last.seed!;
    final users = [
      for (final m in jsonDecode(seed) as List<Object?>)
        if ((m as Map)['role'] == 'user') jsonEncode(m['content']),
    ];
    expect(users.where((u) => u.contains('one')), isEmpty, reason: seed);
    expect(users.first, contains('two'), reason: seed);
  });

  test('closing closes the live conversation, rebuilt or not', () async {
    await stopMidTurn('one', first);
    await handle.sendText('two').join();
    handle.close();
    expect(reopened.single.closed, isTrue);
  });

  group('fresh conversation each turn (MediaTek NPU, LiteRT-LM #4256)', () {
    setUp(() {
      handle = RecoveringConversationHandle(
        first,
        reopen: (messagesJson) async {
          await reopenGate?.future;
          final c = _Conversation(
            'fresh ${reopened.length}',
            seed: messagesJson,
          );
          reopened.add(c);
          return c;
        },
        noRewindReason: 'the NPU executor rolls back one token at most',
        toolCallsOf: nativeToolCalls,
        freshConversationEachTurn: true,
      );
    });

    String textOf(Object? m) =>
        ((m! as Map<String, dynamic>)['content'] as List).single['text']
            as String;

    test('no conversation is sent a second message: each turn after the '
        'first runs on a new one that replays every turn before it', () async {
      expect(await handle.sendText('one').join(), 'Hello there.');
      expect(await handle.sendText('two').join(), 'Hello there.');
      expect(await handle.sendText('three').join(), 'Hello there.');

      expect(first.sent, ['one']);
      expect(first.closed, isTrue);
      expect(
        [for (final c in reopened) c.sent],
        [
          ['two'],
          ['three'],
        ],
      );
      expect(reopened.first.closed, isTrue);
      expect(reopened.last.closed, isFalse);

      final seed = jsonDecode(reopened.last.seed!) as List<dynamic>;
      expect(
        [for (final m in seed) m['role']],
        ['user', 'assistant', 'user', 'assistant'],
      );
      expect(
        [for (final m in seed) textOf(m)],
        ['one', 'Hello there.', 'two', 'Hello there.'],
      );
    });

    test(
      'the first turn runs on the conversation the session opened with',
      () async {
        await handle.sendText('one').join();
        expect(first.sent, ['one']);
        expect(reopened, isEmpty);
      },
    );

    test('a stopped turn is replayed with its partial reply, and the turn '
        'after it still gets a conversation of its own', () async {
      await stopMidTurn('one', first);
      await handle.sendText('two').join();
      await handle.sendText('three').join();
      expect(first.rewinds, isEmpty);
      expect(
        [for (final c in reopened) c.sent],
        [
          ['two'],
          ['three'],
        ],
      );
      final seed = jsonDecode(reopened.first.seed!) as List<dynamic>;
      expect([for (final m in seed) textOf(m)], ['one', 'Hello']);
    });

    test('a turn stopped before it reached the model leaves the conversation '
        'unused, so the next one runs on it', () async {
      await handle.sendText('one').join();
      final gate = Completer<void>();
      reopenGate = gate;
      final second = handle.sendText('two').join();
      await pumpEventQueue();
      handle.cancelGeneration();
      gate.complete();
      expect(await second, isEmpty);
      await handle.sendText('three').join();
      expect(
        [for (final c in reopened) c.sent],
        [
          ['three'],
        ],
      );
    });

    RecoveringConversationHandle freshWithBound() =>
        RecoveringConversationHandle(
          first,
          reopen: (messagesJson) async {
            final c = _Conversation('fresh', seed: messagesJson);
            reopened.add(c);
            return c;
          },
          noRewindReason: 'the NPU executor rolls back one token at most',
          toolCallsOf: nativeToolCalls,
          freshConversationEachTurn: true,
          windDownTimeout: const Duration(milliseconds: 50),
        );

    test('a turn queued behind a healthy, long one waits for it past the '
        'bound: the long one is not cut off, and the next conversation '
        'replays it', () async {
      handle = freshWithBound();
      final gate = first.hold = Completer<void>();
      final a = handle.sendText('one').join();
      await pumpEventQueue();
      final b = handle.sendText('two').join();
      // Several bounds long: the first turn is still generating.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(first.closed, isFalse, reason: 'the healthy turn is not cut off');
      expect(reopened, isEmpty);
      gate.complete();
      expect(await a, 'Hello there.');
      expect(await b, 'Hello there.');
      expect(first.sent, ['one']);
      expect(reopened.single.sent, ['two']);
      final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
      expect([for (final m in seed) textOf(m)], ['one', 'Hello there.']);
    });

    test(
      'a long turn stopped while the next one waits still gets the bound',
      () async {
        handle = freshWithBound();
        first.hold = Completer<void>();
        // A consumer that pauses the first stream and never resumes it.
        final sub = handle.sendText('one').listen((_) {})..pause();
        await pumpEventQueue();
        final b = handle.sendText('two').join();
        await Future<void>.delayed(const Duration(milliseconds: 120));
        handle.cancelGeneration();
        await b.timeout(const Duration(seconds: 2));
        expect(
          reopened,
          isNotEmpty,
          reason: 'rebuilt without the stopped turn',
        );
        await sub.cancel();
      },
    );

    test(
      'off, as on every other backend, turns share one conversation',
      () async {
        final shared = RecoveringConversationHandle(
          _Conversation('shared'),
          reopen: (_) async => throw StateError('no rebuild expected'),
          toolCallsOf: nativeToolCalls,
        );
        expect(shared.freshConversationEachTurn, isFalse);
        await shared.sendText('one').join();
        await shared.sendText('two').join();
      },
    );
  });

  group('rewind', () {
    // Debug logging goes through print in tests too; only the warnings meant
    // for release builds carry the package name.
    List<String> releaseLines(List<String> printed) => [
      for (final line in printed)
        if (line.startsWith('[litertlm_dart]')) line,
    ];

    Map<String, Object?> textReply(String text) => {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': text},
      ],
    };

    test('the turn after a stop rewinds the conversation, with the partial '
        'reply put back, and runs on it', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      expect(await handle.sendText('one').join(), 'Hello there.');
      await stopMidTurn('two', first);

      expect(await handle.sendText('three').join(), 'Hello there.');
      expect(reopened, isEmpty);
      expect(first.closed, isFalse);
      expect(first.sent, ['one', 'two', 'three']);
      expect(first.rewinds, [textReply('Hello')]);
      // The conversation is healthy again: no second recovery.
      await handle.sendText('four').join();
      expect(first.rewinds, hasLength(1));
    });

    test('a stopped audio turn uses exact native rewind', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      final gate = first.hold = Completer<void>();
      final stopped = handle
          .sendText('listen', audioBytes: Uint8List.fromList([1, 2]))
          .join();
      await pumpEventQueue();
      handle.cancelGeneration();
      gate.complete();
      expect(await stopped, 'Hello');

      expect(await handle.sendText('what did it say?').join(), 'Hello there.');
      expect(reopened, isEmpty);
      expect(first.rewinds, [
        {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'Hello'},
          ],
        },
      ]);
    });

    test('a stop that reached native after the turn had finished keeps the '
        'conversation as it is, quietly', () async {
      first.rewindOutcome = StoppedTurnRewind.notCancelled;
      final printed = <String>[];
      await runZoned(
        () async {
          await stopMidTurn('one', first);
          expect(await handle.sendText('two').join(), 'Hello there.');
          await handle.sendText('three').join();
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(first.rewinds, hasLength(1));
      expect(first.sent, ['one', 'two', 'three']);
      expect(first.closed, isFalse);
      expect(reopened, isEmpty);
      expect(releaseLines(printed), isEmpty);
    });

    test('a conversation that cannot rewind is rebuilt quietly', () async {
      final printed = <String>[];
      await runZoned(
        () async {
          await stopMidTurn('one', first);
          await handle.sendText('two').join();
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(first.rewinds, hasLength(1));
      expect(reopened.single.sent, ['two']);
      expect(releaseLines(printed), isEmpty);
    });

    test('a failed rewind rebuilds the conversation and says so in release '
        'builds', () async {
      first.rewindOutcome = StoppedTurnRewindException(13, 'prefill failed');
      final printed = <String>[];
      await runZoned(
        () async {
          await stopMidTurn('one', first);
          expect(await handle.sendText('two').join(), 'Hello there.');
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(first.closed, isTrue);
      expect(reopened.single.sent, ['two']);
      final warning = releaseLines(printed).single;
      expect(warning, contains('could not rewind'));
      expect(warning, contains('prefill failed'));
    });

    test('on the NPU a stop rebuilds without trying to rewind', () async {
      handle = RecoveringConversationHandle(
        first,
        toolCallsOf: nativeToolCalls,
        reopen: (messagesJson) async {
          final c = _Conversation('rebuilt', seed: messagesJson);
          reopened.add(c);
          return c;
        },
        noRewindReason: 'the NPU executor rolls back one token at most',
      );
      first.rewindOutcome = StoppedTurnRewind.rewound;
      await stopMidTurn('one', first);
      await handle.sendText('two').join();
      expect(first.rewinds, isEmpty);
      expect(reopened.single.sent, ['two']);
    });

    test('a stop during the rewind is not sent to native: the rewind '
        'finishes and the turn returns before reaching the model', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      await stopMidTurn('one', first);
      final cancelsAfterStop = first.cancels;

      final gate = first.rewindGate = Completer<void>();
      final pending = handle.sendText('two').join();
      await pumpEventQueue();
      handle.cancelGeneration();
      expect(
        first.cancels,
        cancelsAfterStop,
        reason: 'a native cancel would abort the rewind\'s prefill',
      );
      gate.complete();

      expect(await pending, isEmpty);
      expect(first.sent, ['one']);
      // Rewound and nothing generated since: the next turn just runs.
      first.rewindGate = null;
      expect(await handle.sendText('three').join(), 'Hello there.');
      expect(first.rewinds, hasLength(1));
      expect(reopened, isEmpty);
    });

    test('closing during a rewind hands the conversation to the native '
        'handle, which waits for the rewind; the turn then fails', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      await stopMidTurn('one', first);

      final gate = first.rewindGate = Completer<void>();
      final pending = handle.sendText('two').join();
      await pumpEventQueue();
      handle.close();
      expect(first.closed, isTrue);
      gate.complete();

      await expectLater(pending, throwsStateError);
      expect(first.sent, ['one'], reason: 'nothing is sent after a close');
      expect(reopened, isEmpty);
    });

    test('a stopped turn that winds down after the next turn started is '
        'rebuilt, not rewound: its reply is not known in time', () async {
      handle = RecoveringConversationHandle(
        first,
        toolCallsOf: nativeToolCalls,
        reopen: (messagesJson) async {
          final c = _Conversation('rebuilt', seed: messagesJson);
          reopened.add(c);
          return c;
        },
        windDownTimeout: const Duration(milliseconds: 100),
      );
      first.rewindOutcome = StoppedTurnRewind.rewound;
      final sub = handle.sendText('one').listen(null)..pause();
      await pumpEventQueue();
      handle.cancelGeneration();

      expect(await handle.sendText('two').join(), 'Hello there.');
      expect(first.rewinds, isEmpty);
      expect(reopened.single.sent, ['two']);

      // When it does wind down, it is no longer the latest turn: the
      // conversation it damaged was already replaced, so it marks nothing —
      // no rewind with its reply, and no second rebuild of a healthy one.
      reopened.single.rewindOutcome = StoppedTurnRewind.rewound;
      await sub.cancel();
      expect(await handle.sendText('three').join(), 'Hello there.');
      expect(reopened.single.rewinds, isEmpty);
      expect(reopened, hasLength(1));
      expect(reopened.single.sent, ['two', 'three']);
    });

    test('a turn whose subscription was cancelled without waiting is waited '
        'for, then rewound with its reply', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      final gate = first.hold = Completer<void>();
      final sub = handle.sendText('one').listen(null);
      await pumpEventQueue();
      // Not awaited: the next turn starts while this one is still winding
      // down, and must not run before its end is known.
      unawaited(sub.cancel());
      final next = handle.sendText('two').join();
      await pumpEventQueue();
      expect(first.sent, ['one'], reason: 'two waits for one to end');
      gate.complete();

      expect(await next, 'Hello there.');
      // An async* turn hears of the cancel only at its next chunk, which is
      // then part of what was produced.
      expect(first.rewinds, [textReply('Hello there.')]);
      expect(first.sent, ['one', 'two']);
    });

    test('a turn native cancelled though nobody stopped it fails, and the next '
        'turn rebuilds instead of rewinding', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      first.failWith = const LiteRtLmTurnCancelledException();
      await expectLater(
        handle.sendText('one').join(),
        throwsA(isA<LiteRtLmTurnCancelledException>()),
      );
      expect(await handle.sendText('two').join(), 'Hello there.');
      expect(first.rewinds, isEmpty);
      expect(reopened.single.sent, ['two']);
      final seed = reopened.single.seed;
      expect(seed, isNull, reason: 'the poisoned turn is not replayed');
    });

    test('a forced rebuild preserves earlier media and says why in release '
        'builds', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      final printed = <String>[];
      await runZoned(
        () async {
          await handle.sendText('look', imageBytes: [Uint8List(3)]).join();
          first.failWith = const LiteRtLmTurnCancelledException();
          await expectLater(handle.sendText('one').join(), throwsA(anything));
          await handle.sendText('two').join();
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(reopened, hasLength(1));
      expect(
        releaseLines(printed).single,
        contains('native cancelled a turn that was not stopped'),
      );
      final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
      expect((seed.first as Map)['content'], [
        {'type': 'image', 'blob': 'AAAA'},
        {'type': 'text', 'text': 'look'},
      ]);
    });

    test('the thought marker matches what core extracts from a thought '
        'chunk', () {
      final text = LiteRtLmFfiClient.extractTextFromResponse(
        '{"role":"assistant","channels":{"thought":"hmm"}}',
      );
      expect(text, startsWith(thoughtChunkPrefix));
    });

    test('thought chunks are not put back as reply text', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      first.lead = ['${thoughtChunkPrefix}hmm, the sea<channel|>'];
      final gate = first.hold = Completer<void>();
      final out = <String>[];
      await for (final chunk in handle.sendText('one')) {
        out.add(chunk);
        if (chunk == 'Hello' && !gate.isCompleted) {
          handle.cancelGeneration();
          gate.complete();
        }
      }
      await handle.sendText('two').join();
      expect(out.first, startsWith('<|channel>thought'));
      expect(first.rewinds, [textReply('Hello')]);
    });

    group('the end-of-turn chunk (finish reason, executor statistics)', () {
      const endOfTurn =
          '{"role":"assistant","finish_reason":"stop","executor_stats":'
          '{"module_name":"LLM","metrics":{"plain_steps":2}}}';
      Map<String, Object?> user(String text) => {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': text},
        ],
      };

      test('is not replayed as reply text after a rebuild', () async {
        first.lead = [endOfTurn];
        final out = await handle.chatRawMessage(jsonEncode(user('one'))).join();
        expect(out, contains(endOfTurn), reason: 'the raw stream carries it');
        first.failWith = const LiteRtLmTurnCancelledException();
        await expectLater(
          handle.chatRawMessage(jsonEncode(user('bad'))).join(),
          throwsA(anything),
        );
        await handle.chatRawMessage(jsonEncode(user('two'))).join();
        expect(jsonDecode(reopened.single.seed!), [
          user('one'),
          textReply('Hello there.'),
        ]);
      });

      test('does not count as produced text: a turn stopped with nothing '
          'else is taken back', () async {
        first
          ..rewindOutcome = StoppedTurnRewind.rewound
          ..lead = [endOfTurn]
          ..silent = true;
        final gate = first.hold = Completer<void>();
        await for (final _ in handle.chatRawMessage(jsonEncode(user('one')))) {
          handle.cancelGeneration();
          gate.complete();
        }
        await handle.chatRawMessage(jsonEncode(user('two'))).join();
        expect(first.rewinds, [null]);
      });
    });

    test('a turn queued behind a healthy, long one waits for it: the long '
        'one is not cut off and nothing is rebuilt', () async {
      handle = RecoveringConversationHandle(
        first,
        toolCallsOf: nativeToolCalls,
        reopen: (messagesJson) async {
          final c = _Conversation('rebuilt', seed: messagesJson);
          reopened.add(c);
          return c;
        },
        windDownTimeout: const Duration(milliseconds: 50),
      );
      final gate = first.hold = Completer<void>();
      final a = handle.sendText('one').join();
      await pumpEventQueue();
      final b = handle.sendText('two').join();
      // Longer than the bound: the first turn is still generating.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(first.closed, isFalse);
      expect(reopened, isEmpty);
      gate.complete();
      expect(await a, 'Hello there.');
      expect(await b, 'Hello there.');
      expect(first.sent, ['one', 'two']);
      expect(reopened, isEmpty);
    });

    test(
      'two turns that wait on the same stopped one recover it once',
      () async {
        first.rewindOutcome = StoppedTurnRewind.rewound;
        final gate = first.hold = Completer<void>();
        final stopped = handle.sendText('one').join();
        await pumpEventQueue();
        handle.cancelGeneration();
        final second = handle.sendText('two').join();
        final third = handle.sendText('three').join();
        await pumpEventQueue();
        gate.complete();
        await stopped;
        expect(await second, 'Hello there.');
        expect(await third, 'Hello there.');
        expect(first.rewinds, hasLength(1));
        expect(reopened, isEmpty);
        expect(first.sent, ['one', 'two', 'three']);
      },
    );

    test('a stop that lands while a turn waits for the previous one keeps it '
        'from generating', () async {
      final gate = first.hold = Completer<void>();
      final a = handle.sendText('one').join();
      await pumpEventQueue();
      final b = handle.sendText('two').join();
      await pumpEventQueue();
      handle.cancelGeneration();
      gate.complete();
      await a;
      expect(await b, isEmpty);
      expect(first.sent, ['one'], reason: 'two never reached the model');
    });

    test('a close that lands while a turn waits fails that turn without '
        'opening a conversation', () async {
      final gate = first.hold = Completer<void>();
      final a = handle.sendText('one').join();
      await pumpEventQueue();
      final b = handle.sendText('two').join();
      await pumpEventQueue();
      handle.close();
      gate.complete();
      expect(await a, 'Hello', reason: 'the close cancelled it');
      await expectLater(b, throwsStateError);
      expect(first.sent, ['one']);
      expect(reopened, isEmpty);
    });

    test('a turn that starts during a long rewind waits for it, past the '
        'wind-down bound, instead of rebuilding under it', () async {
      handle = RecoveringConversationHandle(
        first,
        toolCallsOf: nativeToolCalls,
        reopen: (messagesJson) async {
          final c = _Conversation('rebuilt', seed: messagesJson);
          reopened.add(c);
          return c;
        },
        windDownTimeout: const Duration(milliseconds: 50),
      );
      first.rewindOutcome = StoppedTurnRewind.rewound;
      await stopMidTurn('one', first);
      final gate = first.rewindGate = Completer<void>();
      final second = handle.sendText('two').join();
      await pumpEventQueue();
      final third = handle.sendText('three').join();
      // Longer than the bound: the rewind is still running.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      gate.complete();
      expect(await second, 'Hello there.');
      expect(await third, 'Hello there.');
      expect(first.rewinds, hasLength(1));
      expect(reopened, isEmpty);
      expect(first.sent, ['one', 'two', 'three']);
    });

    test('a failed rewind rebuilds with earlier media intact', () async {
      first.rewindOutcome = const StoppedTurnRewindException(13, 'boom');
      final printed = <String>[];
      await runZoned(
        () async {
          await handle.sendText('a', imageBytes: [Uint8List(3)]).join();
          await stopMidTurn('one', first);
          await handle.sendText('two').join();
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(releaseLines(printed).single, contains('could not rewind'));
      final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
      expect((seed.first as Map)['content'], [
        {'type': 'image', 'blob': 'AAAA'},
        {'type': 'text', 'text': 'a'},
      ]);
    });

    test(
      'an error that is not a rewind failure is not taken for one',
      () async {
        first.rewindOutcome = StateError('a bug');
        await stopMidTurn('one', first);
        await expectLater(handle.sendText('two').join(), throwsStateError);
        expect(reopened, isEmpty, reason: 'no rebuild hides the error');
        // The stop is still pending, its reply kept: the next turn tries the
        // rewind again rather than hiding the error with a rebuild.
        first.rewindOutcome = StoppedTurnRewind.rewound;
        expect(await handle.sendText('three').join(), 'Hello there.');
        expect(first.rewinds, [textReply('Hello'), textReply('Hello')]);
        expect(reopened, isEmpty);
      },
    );

    test('a turn started before the stopped one has wound down rewinds with '
        'its reply', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      final gate = first.hold = Completer<void>();
      final stopped = handle.sendText('one').join();
      await pumpEventQueue();
      handle.cancelGeneration();

      final next = handle.sendText('two').join();
      await pumpEventQueue();
      gate.complete();
      await stopped;
      expect(await next, 'Hello there.');

      expect(first.rewinds, [textReply('Hello')]);
      expect(first.sent, ['one', 'two']);
      expect(reopened, isEmpty);
    });
  });

  group('after a turn native ended context_full (section 23)', () {
    /// Runs a turn whose input native refused as not fitting the window.
    Future<void> contextFullTurn(String text, _Conversation live) async {
      live
        ..failWith = Exception('Stream error: RESOURCE_EXHAUSTED')
        ..turnEnd = NativeLastTurnEnd.contextFull;
      await expectLater(handle.sendText(text).join(), throwsException);
    }

    test('the next turn first rewinds the conversation to the checkpoint, '
        'and runs on it', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      expect(await handle.sendText('one').join(), 'Hello there.');
      await contextFullTurn('too long', first);
      first.turnEnd = NativeLastTurnEnd.completed;

      expect(await handle.sendText('two').join(), 'Hello there.');
      expect(first.rewinds, hasLength(1));
      expect(first.sent, ['one', 'too long', 'two']);
      expect(reopened, isEmpty, reason: 'nothing of the history is dropped');
    });

    test('where it cannot rewind, it is rebuilt from the history, which the '
        'refused input is not in', () async {
      handle = RecoveringConversationHandle(
        first,
        toolCallsOf: nativeToolCalls,
        reopen: (messagesJson) async {
          final c = _Conversation('rebuilt', seed: messagesJson);
          reopened.add(c);
          return c;
        },
        noRewindReason: 'this model keeps linear attention state',
      );
      expect(await handle.sendText('one').join(), 'Hello there.');
      await contextFullTurn('too long', first);

      expect(await handle.sendText('two').join(), 'Hello there.');
      expect(first.rewinds, isEmpty);
      expect(first.closed, isTrue);
      final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
      expect(
        [for (final m in seed) ((m as Map)['content'] as List).single['text']],
        ['one', 'Hello there.'],
      );
    });

    test('a turn that failed otherwise is rebuilt without it, not rewound '
        '(native does not rewind a failed send)', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      first
        ..failWith = Exception('Stream error: INTERNAL')
        ..turnEnd = NativeLastTurnEnd.failed;
      await expectLater(handle.sendText('one').join(), throwsException);
      await handle.sendText('two').join();
      expect(first.rewinds, isEmpty);
      expect(reopened, hasLength(1));
    });

    test('a send refused before it started leaves nothing to undo', () async {
      first
        ..failWith = Exception('refused')
        ..turnEnd = NativeLastTurnEnd.refused;
      await expectLater(handle.sendText('one').join(), throwsException);
      await handle.sendText('two').join();
      expect(first.rewinds, isEmpty);
      expect(reopened, isEmpty);
    });

    test(
      'a session that cannot rewind keeps earlier images in every rebuild',
      () async {
        handle = RecoveringConversationHandle(
          first,
          toolCallsOf: nativeToolCalls,
          reopen: (messagesJson) async {
            final c = _Conversation(
              'rebuilt ${reopened.length}',
              seed: messagesJson,
            );
            reopened.add(c);
            return c;
          },
          noRewindReason: 'the NPU executor rolls back one token at most',
        );
        await handle
            .sendText(
              'look',
              imageBytes: [
                Uint8List.fromList([1, 2]),
              ],
            )
            .join();
        await stopMidTurn('one', first);
        await handle.sendText('two').join();
        await stopMidTurn('three', reopened.single);
        await handle.sendText('four').join();
        expect(reopened, hasLength(2));
        for (final rebuilt in reopened) {
          final seed = jsonDecode(rebuilt.seed!) as List<dynamic>;
          expect((seed.first as Map)['content'], [
            {'type': 'image', 'blob': 'AQI='},
            {'type': 'text', 'text': 'look'},
          ]);
        }
      },
    );

    test('a turn whose recovery fails before its send reports no turn end, '
        'not the previous turn\'s context_full', () async {
      expect(await handle.sendText('one').join(), 'Hello there.');
      await contextFullTurn('too long', first);
      expect(handle.lastTurnEnd, NativeLastTurnEnd.contextFull);
      first.rewindOutcome = StateError('client closed');
      await expectLater(handle.sendText('two').join(), throwsStateError);
      expect(handle.lastTurnEnd, isNull);
    });

    test('a turn that failed for want of resources (RESOURCE_EXHAUSTED '
        'without the context-window mark) fails, is not in the history, and '
        'the next turn rebuilds the conversation without it', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      expect(await handle.sendText('one').join(), 'Hello there.');
      first
        ..failWith = Exception('Stream error: RESOURCE_EXHAUSTED: allocation')
        ..turnEnd = NativeLastTurnEnd.failed
        ..turnCode = absResourceExhausted;
      await expectLater(handle.sendText('big').join(), throwsException);
      expect(await handle.sendText('two').join(), 'Hello there.');
      expect(first.rewinds, isEmpty, reason: 'native does not rewind it');
      final seed = jsonDecode(reopened.single.seed!) as List<dynamic>;
      expect(
        [
          for (final m in seed)
            if ((m as Map)['role'] == 'user')
              ((m['content'] as List).single as Map)['text'],
        ],
        ['one'],
      );
      expect(reopened.single.sent, ['two']);
    });

    test('another failure is taken out the same way', () async {
      first
        ..failWith = Exception('Stream error: INTERNAL')
        ..turnEnd = NativeLastTurnEnd.failed
        ..turnCode = 13;
      await expectLater(handle.sendText('one').join(), throwsException);
      await handle.sendText('two').join();
      expect(seededUsers(reopened.single), isEmpty);
    });

    test('an error after the consumer asked to stop is the stop\'s: the turn '
        'ends cleanly with what it produced, which is put back', () async {
      first
        ..rewindOutcome = StoppedTurnRewind.rewound
        ..errorAfterStop = Exception('Stream error: INTERNAL');
      expect(await stopMidTurn('one', first), 'Hello');
      await handle.sendText('two').join();
      expect(first.rewinds.single?['role'], 'assistant', reason: 'put back');
      expect(reopened, isEmpty);
    });

    test('an error after a stop that came before any text: the turn is taken '
        'out, as a stop before any text is', () async {
      first
        ..rewindOutcome = StoppedTurnRewind.rewound
        ..errorAfterStop = Exception('Stream error: INTERNAL');
      final gate = first.hold = Completer<void>();
      first.silent = true;
      final pending = handle.sendText('one').join();
      await pumpEventQueue();
      handle.cancelGeneration();
      gate.complete();
      expect(await pending, isEmpty);
      await handle.sendText('two').join();
      expect(first.rewinds, [null]);
    });

    test('an empty chunk is not text: a turn stopped after only that is '
        'taken out', () async {
      first.rewindOutcome = StoppedTurnRewind.rewound;
      final gate = first.hold = Completer<void>();
      first
        ..silent = true
        ..lead = [''];
      final pending = handle.sendText('one').join();
      await pumpEventQueue();
      handle.cancelGeneration();
      gate.complete();
      expect(await pending, isEmpty);
      await handle.sendText('two').join();
      expect(first.rewinds, [null]);
    });
  });
}
