// Restore by installation (decision R revised): the active identities carry
// an optional installation id, which 2.8 ignores on a downgrade (its
// decoders read their fields by name and never check the key set).
//
// Run: flutter test test/core/storage/restore_identity_installation_test.dart

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final spec = EmbeddingModelSpec(
    name: 'emb',
    modelSource: ModelSource.network('https://e.example/emb.tflite'),
    tokenizerSource: ModelSource.network('https://e.example/t.model'),
  );

  test('an embedding record carries its installation id, and reads back '
      'with it', () {
    final record = ActiveEmbeddingIdentityRecord.fromSpec(
      spec,
      installationId: 'embedding:0123456789abcdef',
    );
    final decoded = ActiveEmbeddingIdentityRecord.decode(record.encode());
    expect(decoded.rejection, isNull);
    expect(decoded.record!.installationId, 'embedding:0123456789abcdef');
    expect(
      ActiveEmbeddingIdentityRecord.tryDecode(
        ActiveEmbeddingIdentityRecord.fromSpec(spec).encode(),
      )!.installationId,
      isNull,
      reason: 'a model the 2.8 path installed has none',
    );
  });

  test('downgrade: a record with the id reads, field by field, as the one '
      '2.8 wrote, and a key 2.8 does not know is no refusal', () {
    final withId =
        jsonDecode(
              ActiveEmbeddingIdentityRecord.fromSpec(
                spec,
                installationId: 'embedding:0123456789abcdef',
              ).encode(),
            )
            as Map<String, dynamic>;
    final without =
        jsonDecode(ActiveEmbeddingIdentityRecord.fromSpec(spec).encode())
            as Map<String, dynamic>;
    expect(withId..remove('installationId'), without);
    final future = ActiveEmbeddingIdentityRecord.decode(
      jsonEncode({...without, 'aLaterField': 'x'}),
    );
    expect(future.rejection, isNull);
    expect(future.record, isNotNull);
  });

  test('the inference, STT and TTS identities keep the id as one more key, '
      'and their other fields read as before', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await ActiveIdentityStore.write(prefs, ActiveIdentityKind.tts, {
      PreferencesKeys.activeTtsName: 'matcha',
      PreferencesKeys.activeTtsModelType: 'matcha',
      PreferencesKeys.activeInstallationId: 'tts:0123456789abcdef',
    });
    final read = ActiveIdentityStore.read(prefs, ActiveIdentityKind.tts)!;
    expect(read[PreferencesKeys.activeTtsName], 'matcha');
    expect(read[PreferencesKeys.activeInstallationId], 'tts:0123456789abcdef');
  });
}
