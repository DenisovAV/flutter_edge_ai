// Session.clone() on a model read as keeping linear attention state is
// refused: LiteRT-LM 0.21.0's litert_lm_session_clone shares that state with
// the source. A model whose state could not be read keeps the native clone,
// as up to 0.21.0+1, and its load says so.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/session_ffi.dart'
    show SessionInput, SessionSettings;
import 'package:test/test.dart';

import '../fake_engine_host_fixture.dart';
import '../litertlm_container_fixture.dart';

final class _Client extends LiteRtLmFfiClient {
  final clones = <int>[];

  @override
  Future<int> createSession(SessionSettings settings) async => 0x100;

  @override
  Future<int> sessionClone(int session) async {
    clones.add(session);
    return 0x200;
  }

  @override
  Future<String> sessionDecode(
    int session, {
    List<SessionInput>? inputs,
  }) async => 'decoded';

  @override
  Future<void> sessionDelete(int session) async {}

  @override
  Future<void> shutdown() async {}
}

void main() {
  late Directory tmp;
  late String modelPath;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('session_clone_refusal_');
    modelPath = '${tmp.path}/m.litertlm';
    File(modelPath).writeAsBytesSync(
      litertlmContainer([
        (
          type: sectionTfliteModel,
          modelType: 'tf_lite_prefill_decode',
          bytes: Uint8List(4),
        ),
      ]),
    );
  });

  tearDown(() {
    debugEngineHost = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<(Engine, _Client)> engineWith(bool? state) async {
    final client = _Client();
    final host = FakeEngineHost(client: client, linearState: state);
    debugEngineHost = host;
    final engine = await Engine.create(EngineConfig(modelPath: modelPath));
    addTearDown(engine.close);
    return (engine, client);
  }

  test('linear attention state true: clone is refused before native, '
      'naming why and Conversation.clone()', () async {
    final (engine, client) = await engineWith(true);
    final session = await engine.createSession();
    await expectLater(
      session.clone(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('Session.clone() is not supported on this model'),
            contains('it keeps linear attention state'),
            contains("LiteRT-LM 0.21.0's session clone shares"),
            contains('Conversation.clone()'),
          ),
        ),
      ),
    );
    expect(client.clones, isEmpty);
    // The source session is untouched by the refusal.
    expect(await session.runDecode(), 'decoded');
    await session.close();
    // A closed session is a StateError first, as before.
    await expectLater(session.clone(), throwsStateError);
  });

  for (final (state, what) in [
    (false, 'no linear attention state'),
    (null, 'linear attention state unread'),
  ]) {
    test('$what: clone is the native clone, and a clone of the clone '
        'too', () async {
      final (engine, client) = await engineWith(state);
      final session = await engine.createSession();
      final copy = await session.clone();
      await copy.clone();
      expect(client.clones, [0x100, 0x200]);
    });
  }

  test('a file that cannot be read for linear attention state is unread, '
      'and the load prints what the clones do', () async {
    final bad = '${tmp.path}/not_a_container.litertlm';
    File(bad).writeAsBytesSync(Uint8List(64));
    final printed = <String>[];
    final state = await runZoned(
      () => EngineHost().linearAttentionState(bad),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(state, isNull);
    expect(printed, [
      allOf(
        contains(
          'could not read whether this model keeps linear attention '
          'state',
        ),
        contains('a Conversation.clone() replays the messages'),
        contains(
          "A Session.clone() is LiteRT-LM's native clone, which on a "
          'model with linear attention state shares that state with the '
          'source.',
        ),
      ),
    ]);
  });
}
