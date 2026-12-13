// The close core owns, as every role's object gets it: the same contract
// over an inference model, a session, a speech recognizer, a speech
// synthesizer and an embedding model. (The decision model and the image
// generator close through the same implementation; their own suites hold
// the parts of the contract only they have: deciders, the generation queue.)
//
// Run: flutter test test/lifecycle/core_close_contract_test.dart

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart'
    show
        DecisionModel,
        DecisionModelDescription,
        DecisionSession,
        DecisionSessionRequest,
        EngineTurn,
        ImageGenerationTask,
        ImageGenerator,
        ImageRequest,
        SessionRequest,
        StructuredOutputSupport;
import 'package:flutter_edge_ai/src/interface.dart' show startEngineTurn;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/lifecycle/core_closer.dart'
    show CoreCloser, closeUntimedOf, debugCoreCloseLimit, isRetiredOf;
import 'package:flutter_test/flutter_test.dart';

/// What an engine's close does, as a test sets it.
final class _Engine {
  var closes = 0;

  /// What the engine's close waits for, when set.
  Completer<void>? gate;

  /// Thrown by the engine's close, when set.
  Object? error;

  /// Run, and awaited, inside the engine's close (the engine's own code),
  /// when set.
  FutureOr<void> Function()? during;

  Future<void> close() async {
    closes++;
    await during?.call();
    await gate?.future;
    if (error case final e?) throw e;
  }
}

/// One role's object, as the contract needs it.
typedef _Subject = ({
  Object object,
  Future<void> Function() close,
  bool Function() isClosed,
  void Function(void Function()) addCloseListener,
  _Engine engine,
});

final class _Model extends InferenceModel {
  _Model(this.engine, {this.listsSessions = true});

  final _Engine engine;
  final opened = <_Session>[];

  /// Whether [engineSessions] lists what it opened; an engine may not.
  final bool listsSessions;

  /// Thrown by the close of every session it opens from now on, when set.
  Object? openedCloseError;

  /// Thrown by [engineSessions] while set, as an engine getter might.
  Object? engineSessionsError;

  @override
  StructuredOutputSupport get engineStructuredOutputSupport =>
      const StructuredOutputSupport(keywords: ResponseFormat.dialect);

  /// What an open waits for before it opens, when set (a native lock held
  /// by a running turn).
  Future<void>? openWaitsFor;

  @override
  InferenceModelSession? get session => null;

  @override
  List<InferenceModelSession> get engineSessions {
    if (engineSessionsError case final e?) throw e;
    return listsSessions ? [...opened] : const [];
  }

  @override
  Future<InferenceModelSession> openEngineSession(
    SessionRequest request,
  ) async {
    if (openWaitsFor case final wait?) await wait;
    final s = _Session(
      _Engine()..error = openedCloseError,
      onClosed: opened.remove,
    );
    opened.add(s);
    return s;
  }

  @override
  Future<void> closeModel() => engine.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Session extends InferenceModelSession {
  _Session(this.engine, {this.onClosed});

  final _Engine engine;
  final void Function(_Session)? onClosed;

  @override
  Future<void> closeSession() async {
    await engine.close();
    onClosed?.call(this);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Recognizer extends SpeechRecognizer {
  _Recognizer(this.engine);

  final _Engine engine;

  @override
  String? language;

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async =>
      '';

  @override
  Future<void> closeModel() => engine.close();
}

final class _Synthesizer extends SpeechSynthesizer {
  _Synthesizer(this.engine);

  final _Engine engine;

  @override
  Future<Uint8List> synthesize(String text) async => Uint8List(0);

  @override
  int get sampleRate => 16000;

  @override
  Future<void> closeModel() => engine.close();
}

final class _Embedder extends EmbeddingModel {
  _Embedder(this.engine);

  final _Engine engine;

  @override
  int get dimension => 1;

  @override
  Future<List<double>> embed(
    EmbeddingInput input, {
    required TaskType taskType,
  }) async => const [0.0];

  @override
  Future<void> closeModel() => engine.close();
}

final class _Decision extends DecisionModel {
  _Decision(this.engine);

  final _Engine engine;

  @override
  DecisionModelSpec get spec => DecisionModelSpec(
    name: 'decision',
    files: [DecisionModelFile(source: ModelSource.network('https://h/d.task'))],
  );

  @override
  DecisionModelDescription get description => DecisionModelDescription(
    questionTypes: {DeciderQuestionType.choice},
    maxInputTokens: 8,
    backends: {PreferredBackend.cpu},
  );

  @override
  PreferredBackend get activeBackend => PreferredBackend.cpu;

  @override
  Future<DecisionSession> openSession(DecisionSessionRequest request) =>
      throw UnimplementedError();

  @override
  Future<void> closeModel() => engine.close();
}

final class _Generator extends ImageGenerator {
  _Generator(this.engine);

  final _Engine engine;

  @override
  ImageGenModelSpec get spec => ImageGenModelSpec(
    name: 'image',
    files: [ImageGenModelFile(source: ModelSource.network('https://h/i.gguf'))],
  );

  @override
  PreferredBackend get activeBackend => PreferredBackend.cpu;

  @override
  ImageGenerationTask runGeneration(ImageRequest request) =>
      throw UnimplementedError();

  @override
  Future<void> closeModel() => engine.close();
}

final _roles = <String, _Subject Function()>{
  'a decision model': () {
    final e = _Engine();
    final o = _Decision(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
  'an image generator': () {
    final e = _Engine();
    final o = _Generator(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
  'an inference model': () {
    final e = _Engine();
    final o = _Model(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
  'a session': () {
    final e = _Engine();
    final o = _Session(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
  'a speech recognizer': () {
    final e = _Engine();
    final o = _Recognizer(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
  'a speech synthesizer': () {
    final e = _Engine();
    final o = _Synthesizer(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
  'an embedding model': () {
    final e = _Engine();
    final o = _Embedder(e);
    return (
      object: o,
      close: o.close,
      isClosed: () => o.isClosed,
      addCloseListener: o.addCloseListener,
      engine: e,
    );
  },
};

/// What [body] prints.
Future<List<String>> _printed(Future<void> Function() body) async {
  final lines = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => lines.add(line),
    ),
  );
  return lines;
}

void main() {
  for (final MapEntry(key: role, value: make) in _roles.entries) {
    group(role, () {
      test('a close runs the engine\'s close once; every later close joins '
          'it; the listeners run once, when it has ended', () async {
        final s = make();
        s.engine.gate = Completer<void>();
        var fired = 0;
        s.addCloseListener(() => fired++);

        final first = s.close();
        final second = s.close();
        await pumpEventQueue();
        expect(isRetiredOf(s.object), isTrue);
        expect(s.isClosed(), isFalse);
        expect(fired, 0);

        s.engine.gate!.complete();
        await first;
        await second;
        await s.close();
        expect(s.engine.closes, 1);
        expect(s.isClosed(), isTrue);
        expect(fired, 1);
        var late = 0;
        s.addCloseListener(() => late++);
        expect(late, 1, reason: 'added after the close: runs at once');
      });

      test('a close the engine asks for, and awaits, from its own close joins '
          'it without waiting on itself', () async {
        final s = make();
        s.engine.during = s.close;

        await s.close().timeout(const Duration(seconds: 2));
        expect(s.engine.closes, 1);
        expect(s.isClosed(), isTrue);
      });

      test('a failing engine close still runs the listeners and ends the '
          'close; its error reaches every caller', () async {
        final s = make();
        s.engine.error = StateError('native close failed');
        var fired = 0;
        s.addCloseListener(() => fired++);

        final first = s.close();
        final second = s.close();
        await expectLater(first, throwsStateError);
        await expectLater(second, throwsStateError);
        expect(fired, 1);
        expect(s.isClosed(), isTrue);
      });

      test('a later close, after a failed one has ended, gets its error and '
          'runs nothing again', () async {
        final s = make();
        s.engine.error = StateError('native close failed');
        await expectLater(s.close(), throwsStateError);
        await expectLater(s.close(), throwsStateError);
        expect(s.engine.closes, 1);
      });

      test('a listener that throws, also one added after the close, is said '
          'and does not stop the others', () async {
        final s = make();
        var later = 0;
        s.addCloseListener(() => throw StateError('listener'));
        s.addCloseListener(() => later++);
        final printed = await _printed(() async {
          await s.close();
          s.addCloseListener(() => throw StateError('late listener'));
        });
        expect(later, 1);
        expect(
          printed.where((l) => l.contains('close listener')),
          hasLength(2),
        );
      });

      test(
        'core\'s untimed close from the engine\'s own close joins it',
        () async {
          final s = make();
          s.engine.during = () => CoreCloser.of(s.object).closeUntimed();
          await s.close().timeout(const Duration(seconds: 2));
          expect(s.engine.closes, 1);
        },
      );

      test('a close that has not ended in time fails the wait, is said in '
          'release builds, and keeps running', () async {
        debugCoreCloseLimit = const Duration(milliseconds: 20);
        addTearDown(() => debugCoreCloseLimit = null);
        final s = make();
        s.engine.gate = Completer<void>();
        var fired = 0;
        s.addCloseListener(() => fired++);

        final printed = await _printed(() async {
          await expectLater(s.close(), throwsA(isA<TimeoutException>()));
        });
        expect(printed, contains(contains('has not finished closing')));
        expect(fired, 0);

        s.engine.gate!.complete();
        await pumpEventQueue();
        expect(fired, 1);
        expect(s.isClosed(), isTrue);
      });
    });
  }

  test('a session whose close throws inside the model\'s close is said, '
      'not thrown, and the engine still closes', () async {
    final e = _Engine();
    final model = _Model(e);
    final session = await model.openSession() as _Session;
    session.engine.error = StateError('session close failed');

    final printed = await _printed(model.close);

    expect(e.closes, 1);
    expect(model.isClosed, isTrue);
    expect(printed, contains(contains('session close failed')));
  });

  test(
    'an inference model closes its open sessions before its engine',
    () async {
      final e = _Engine();
      final model = _Model(e);
      final order = <String>[];
      final session = await model.openSession() as _Session;
      session.engine.during = () => order.add('session');
      e.during = () => order.add('model');

      await model.close();

      expect(order, ['session', 'model']);
      expect(session.isClosed, isTrue);
    },
  );

  test('core closes a session it opened before the engine\'s close, also '
      'when the engine does not list it', () async {
    final e = _Engine();
    final model = _Model(e, listsSessions: false);
    final order = <String>[];
    final session = await model.openSession() as _Session;
    session.engine.during = () => order.add('session');
    e.during = () => order.add('model');

    await model.close();

    expect(order, ['session', 'model']);
    expect(session.isClosed, isTrue);
  });

  test('a model close started from a session\'s engine code still waits for '
      'that session\'s close before the engine\'s', () async {
    final e = _Engine();
    final model = _Model(e);
    final order = <String>[];
    final session = await model.openSession() as _Session;
    final gate = session.engine.gate = Completer<void>();
    session.engine.during = () => order.add('session starts');
    e.during = () => order.add('model');

    // The session's engine code (a listener made during one of its turns)
    // asks for the model's close.
    final closing = CoreCloser.of(session)
        .runInEngine(() => closeUntimedOf(model));
    await pumpEventQueue();
    expect(order, ['session starts']);

    gate.complete();
    await closing;
    await CoreCloser.of(model).closeUntimed();
    expect(order, ['session starts', 'model']);
  });

  test(
    'a session callback that awaits its model\'s close, while the '
    'session\'s close waits for that callback, does not wait for itself',
    () async {
      debugCoreCloseLimit = const Duration(seconds: 1);
      addTearDown(() => debugCoreCloseLimit = null);
      final model = _Model(_Engine());
      final session = await model.openSession() as _Session;
      final callbackDone = Completer<void>();
      session.engine.during = () => callbackDone.future;

      await CoreCloser.of(session).runInEngine(() async {
        await model.close();
      });
      callbackDone.complete();

      await CoreCloser.of(model)
          .closeUntimed()
          .timeout(const Duration(seconds: 2));
      expect(session.isClosed, isTrue);
      expect(model.isClosed, isTrue);
    },
  );

  test('a close hook that closes an object its close does not own waits for '
      'that close', () async {
    final model = _Model(_Engine());
    final a = await model.openSession() as _Session;
    final b = await model.openSession() as _Session;
    final gate = b.engine.gate = Completer<void>();
    a.engine.during = b.close;

    var aClosed = false;
    final closing = a.close().then((_) => aClosed = true);
    await pumpEventQueue();
    expect(aClosed, isFalse, reason: 'it did not wait for the other close');

    gate.complete();
    await closing;
    expect(b.isClosed, isTrue);
    await model.close();
  });

  test(
    'the engine session of a structured session the engine does not list: '
    'its code awaiting the model\'s close does not wait for itself',
    () async {
      debugCoreCloseLimit = const Duration(seconds: 1);
      addTearDown(() => debugCoreCloseLimit = null);
      final model = _Model(_Engine(), listsSessions: false);
      await model.openSession(responseFormat: ResponseFormat.jsonObject());
      final engineSession = model.opened.single;
      final callbackDone = Completer<void>();
      engineSession.engine.during = () => callbackDone.future;

      await CoreCloser.of(engineSession).runInEngine(() async {
        await model.close();
      });
      callbackDone.complete();

      await CoreCloser.of(model)
          .closeUntimed()
          .timeout(const Duration(seconds: 2));
      expect(engineSession.isClosed, isTrue);
      expect(model.isClosed, isTrue);
    },
  );

  test('a close asked from engine code never throws synchronously, even '
      'when an engine getter it reads fails', () async {
    final model = _Model(_Engine());
    final session = await model.openSession() as _Session;
    model.engineSessionsError = StateError('getter failed');
    late final Future<void> closing;
    CoreCloser.of(session).runInEngine(() {
      closing = model.close();
    });
    model.engineSessionsError = null;
    await closing;
    await CoreCloser.of(model).closeUntimed();
    expect(model.isClosed, isTrue);
  });

  test('an open the close overtook fails with the StateError "closed", even '
      'when closing what it opened fails', () async {
    final printed = await _printed(() async {
      final e = _Engine();
      final model = _Model(e);
      final opening = Completer<void>();
      model.openWaitsFor = opening.future;
      final open = model.openSession();
      await pumpEventQueue();
      final closing = model.close();
      model.openedCloseError = StateError('the session would not close');
      opening.complete();
      await expectLater(
        open,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('closed'),
          ),
        ),
      );
      await closing;
    });
    expect(printed, contains(contains('the session would not close')));
  });

  test(
    'a session still opening behind an open session\'s turn does not hold '
    'the close: the open sessions close first, then the open is refused',
    () async {
      debugCoreCloseLimit = const Duration(seconds: 1);
      addTearDown(() => debugCoreCloseLimit = null);
      final model = _Model(_Engine());
      final running = await model.openSession() as _Session;
      // The open waits for the lock the running session holds until it closes.
      final freed = Completer<void>();
      running.engine.during = () {
        if (!freed.isCompleted) freed.complete();
      };
      model.openWaitsFor = freed.future;
      final opening = model.openSession();

      await expectLater(model.close(), completes);
      await expectLater(opening, throwsStateError);
      expect(running.isClosed, isTrue);
    },
  );

  test('a turn core runs that awaits its own session\'s close joins it, while '
      'the session\'s teardown waits for that turn', () async {
    final session = _SelfClosingTurnSession();

    final text = await startEngineTurn(session).text
        .toList()
        .timeout(const Duration(seconds: 2));

    expect(text, ['a']);
    await pumpEventQueue();
    expect(session.isClosed, isTrue);
  });

  test(
    'an inference model refuses a new session once its close has started',
    () async {
      final e = _Engine()..gate = Completer<void>();
      final model = _Model(e);
      final closing = model.close();

      await expectLater(model.openSession(), throwsStateError);
      e.gate!.complete();
      await closing;
    },
  );
}

/// A session whose teardown waits for its running turn, and whose turn
/// closes the session (awaited) before it ends.
final class _SelfClosingTurnSession extends InferenceModelSession {
  final _turnEnded = Completer<void>();

  @override
  EngineTurn startTurn() => EngineTurn(text: _turn(), end: null);

  Stream<String> _turn() async* {
    yield 'a';
    await close();
    _turnEnded.complete();
  }

  @override
  Future<void> closeSession() => _turnEnded.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
