import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtLmModels;
import 'inference_test_helpers.dart' show registerTestEngines;
import 'registry_evidence.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('iOS device: FFI engine create + chat', (tester) async {
    await registerTestEngines();

    // Install model from network (Gemma 3 1B, smallest)
    print('Installing model...');
    await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.litertlm,
        )
        .fromNetwork(
          LiteRtLmModels.gemma3_1bIt.q4Ekv4096.files.first.url,
          token: const String.fromEnvironment('HUGGINGFACE_TOKEN'),
        )
        .install();
    print('Model installed');

    // Create model via plugin
    final model = await FlutterEdgeAi.getActiveModel(
      maxTokens: 512,
      preferredBackend: PreferredBackend.cpu,
    );
    print('Model created');

    // Create session
    final session = await model.openSession(temperature: 0.8, topK: 1);
    print('Session created');

    // Chat
    await session.addQueryChunk(const Message(text: 'Say hi', isUser: true));
    final response = await session.getResponse();
    print('Response: $response');
    expect(response, isNotEmpty);
    await recordEvidence(
      path: await FlutterEdgeAi.getModelPath(
        'Gemma3-1B-IT_multi-prefill-seq_q4_ekv4096.litertlm',
      ),
      backend: model.activeBackend,
      check: 'text',
    );

    await session.close();
    await model.close();
    print('iOS DEVICE TEST PASSED');
  });
}
