// Session.clone() on a model with linear attention state, or one whose state
// could not be read, is refused: LiteRT-LM 0.21.0's litert_lm_session_clone
// shares that state with the source.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/session_ffi.dart'
    show SessionInput, SessionSettings;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

final class _Host extends EngineHost {
  _Host(this._state);

  final bool? _state;
  final client = _Client();

  @override
  String get abi => 'macos_arm64';

  @override
  Future<bool?> linearAttentionState(String path) async => _state;

  @override
  LiteRtLmFfiClient createClient() => client;

  @override
  Future<void> initializeClient(
    LiteRtLmFfiClient client, {
    required String modelPath,
    required String backend,
    required int? maxTokens,
    int? contextWindow,
    required String? cacheDir,
    required bool enableVision,
    required String visionBackend,
    required int maxNumImages,
    required bool enableAudio,
    required String audioBackend,
    required bool? enableSpeculativeDecoding,
    required int? speculativeDecodingMode,
    double? speculativeDecodingLenience,
    List<String>? selectedSignatures,
    int? loraRank,
    int? audioLoraRank,
    required int? numThreads,
    required int? activationDataType,
    required GpuActivationReason? gpuActivationReason,
    required NpuDispatch? npuDispatch,
    required LiteRtLmLogLevel? nativeLogLevel,
    BenchmarkTokens? benchmarkTokens,
    int? maxVisionTokensPerImage,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) async {
    client.libraryForTest = library;
  }
}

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
    final host = _Host(state);
    debugEngineHost = host;
    final engine = await Engine.create(EngineConfig(modelPath: modelPath));
    addTearDown(engine.close);
    return (engine, host.client);
  }

  for (final (state, why) in [
    (true, 'it keeps linear attention state'),
    (null, 'could not be read from its file'),
  ]) {
    test('linear attention state $state: clone is refused before native, '
        'naming why and Conversation.clone()', () async {
      final (engine, client) = await engineWith(state);
      final session = await engine.createSession();
      await expectLater(
        session.clone(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Session.clone() is not supported on this model'),
              contains(why),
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
  }

  test('no linear attention state: clone is the native clone, and a clone '
      'of the clone too', () async {
    final (engine, client) = await engineWith(false);
    final session = await engine.createSession();
    final copy = await session.clone();
    await copy.clone();
    expect(client.clones, [0x100, 0x200]);
  });
}
