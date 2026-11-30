import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtLmModels;
import 'inference_test_helpers.dart' show registerTestEngines;
import 'registry_evidence.dart';

final _url = LiteRtLmModels.gemma3_1bIt.q4Ekv4096.files.first.url;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('iOS: Gemma3-1B GPU text', (t) async {
    await registerTestEngines();

    await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.litertlm,
        )
        .fromNetwork(
          _url,
          token: const String.fromEnvironment('HUGGINGFACE_TOKEN'),
        )
        .install();

    final model = await FlutterEdgeAi.getActiveModel(
      maxTokens: 4096,
      preferredBackend: PreferredBackend.gpu,
    );

    final session = await model.openSession(temperature: 0.8, topK: 1);
    await session.addQueryChunk(
      const Message(text: 'What is 2+2?', isUser: true),
    );
    final r = await session.getResponse();
    print('[Gemma3-1B GPU] $r');
    expect(r, isNotEmpty);
    await recordEvidence(
      path: await FlutterEdgeAi.getModelPath(Uri.parse(_url).pathSegments.last),
      backend: model.activeBackend,
      check: 'text',
    );

    await session.close();
    await model.close();
    print('PASSED');
  }, timeout: const Timeout(Duration(minutes: 15)));
}
