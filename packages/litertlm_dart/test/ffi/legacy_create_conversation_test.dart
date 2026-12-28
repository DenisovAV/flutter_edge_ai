// LiteRtLmFfiClient.createConversation, deprecated and kept on the 0.21 line
// because the published flutter_edge_ai_litertlm 1.25.x tests call it: it
// reads the loaded bundle's linear attention state itself (once per load)
// and turns the channel filter off where the model cannot rewind, and each
// call closes the conversation the previous one opened.
// ignore_for_file: deprecated_member_use_from_same_package
@TestOn('vm')
library;

import 'dart:ffi';
import 'dart:io';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmConversation, LiteRtLmConversationConfig;
import 'package:litertlm_dart/internal.dart' show Sampler;
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:test/test.dart';

import '../fake_bindings_fixture.dart';

const _sampling = Sampler(temperature: 0, topK: 1, topP: 1, randomSeed: 0);

void main() {
  for (final (backend, Future<bool> Function(String) read, calls) in [
    ('npu', (_) async => false, [false]),
    ('cpu', (_) async => true, [false]),
    ('gpu', (_) async => true, [false]),
    (
      'cpu',
      (String path) async =>
          throw PathNotFoundException(path, const OSError('missing')),
      [false],
    ),
    ('cpu', (_) async => false, <bool>[]),
    ('gpu', (_) async => false, <bool>[]),
  ]) {
    test('$backend: filter calls $calls', () async {
      final client = _RecordingClient()
        ..loadedModelForTest(backend: backend, modelPath: 'model.litertlm')
        ..linearAttentionStateReader = read;
      await client.createConversation(sampling: _sampling);
      expect(client.filterCalls, calls);
    });
  }

  test('reads the file once per load, again after a new load', () async {
    var reads = 0;
    final client = _RecordingClient()
      ..loadedModelForTest(backend: 'cpu', modelPath: 'model.litertlm')
      ..linearAttentionStateReader = (_) async {
        reads++;
        return false;
      };
    await client.createConversation(sampling: _sampling);
    await client.createConversation(sampling: _sampling);
    expect(reads, 1);
    client.loadedModelForTest(backend: 'cpu', modelPath: 'model.litertlm');
    await client.createConversation(sampling: _sampling);
    expect(reads, 2);
  });

  test('a conversation with tools keeps its thoughts', () async {
    final client = _RecordingClient()
      ..loadedModelForTest(backend: 'cpu', modelPath: 'model.litertlm')
      ..linearAttentionStateReader = (_) async => false;
    await client.createConversation(
      sampling: _sampling,
      toolsJson: '[{"type":"function","function":{"name":"show_alert"}}]',
    );
    expect(client.filterCalls, [false]);
  });

  test('no loaded model counts as cannot rewind', () async {
    final client = _RecordingClient()..loadedModelForTest(backend: 'cpu');
    await client.createConversation(sampling: _sampling);
    expect(client.filterCalls, [false]);
  });

  test('each call closes the conversation the previous one opened', () async {
    final client = _RecordingClient()
      ..loadedModelForTest(backend: 'cpu', modelPath: 'model.litertlm')
      ..linearAttentionStateReader = (_) async => false;
    await client.createConversation(sampling: _sampling);
    expect(client.deleted, isEmpty);
    await client.createConversation(sampling: _sampling);
    expect(client.deleted, [0x7000]);
    await client.createConversation(sampling: _sampling);
    expect(client.deleted, [0x7000, 0x7010]);
  });
}

/// A client whose conversation create stops at the test seam, with bindings
/// that record the channel filter setter and conversation deletes.
class _RecordingClient extends LiteRtLmFfiClient {
  _RecordingClient() {
    bindingsForTest = fakeBindings({
      'litert_lm_get_last_error_message': keepCallable(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
      ),
      'litert_lm_conversation_config_set_filter_channel_content_from_kv_cache':
          keepCallable(
            NativeCallable<
              UnsignedInt Function(Pointer<LiteRtLmConversationConfig>, Bool)
            >.isolateLocal((
              Pointer<LiteRtLmConversationConfig> _,
              bool filter,
            ) {
              filterCalls.add(filter);
              return 0;
            }, exceptionalReturn: 1),
          ),
      'litert_lm_conversation_delete': keepCallable(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> conv) {
          deleted.add(conv.address);
        }),
      ),
      'litert_lm_conversation_cancel_process': keepCallable(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> _) => 0,
          exceptionalReturn: 1,
        ),
      ),
    });
    structuredCreateForTest = (_, _) async {
      final conv = Pointer<LiteRtLmConversation>.fromAddress(
        0x7000 + _created++ * 0x10,
      );
      registerLiveForTest(conv);
      return conv;
    };
  }

  final filterCalls = <bool>[];
  final deleted = <int>[];
  int _created = 0;
}
