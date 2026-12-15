// The deprecated calls verify the legacy singleton lane until 3.0.
// ignore_for_file: deprecated_member_use

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_executortorch/flutter_edge_ai_executortorch.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_platform.dart';

InferenceModelSpec spec() => InferenceModelSpec(
  name: 'llama32',
  modelSource: kIsWeb
      ? ModelSource.network('https://models.invalid/llama32.ptc')
      : ModelSource.file('/models/llama32.pte'),
  modelType: edge.ModelType.llama,
  fileType: edge.ModelFileType.pte,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('registry claims only declared .pte specs', () {
    const provider = ExecuTorchEngineProvider();
    for (final type in edge.ModelFileType.values) {
      final s = InferenceModelSpec(
        name: 'm',
        modelSource: kIsWeb
            ? ModelSource.network('https://models.invalid/m.bin')
            : ModelSource.file('/models/m.bin'),
        modelType: edge.ModelType.general,
        fileType: type,
      );
      expect(
        provider.canHandle(s),
        type == edge.ModelFileType.pte,
        reason: '$type must not route to ExecuTorch',
      );
    }
  });

  test('createModel loads through the platform seam and reports the backend',
      () async {
    final platform = FakeExecuTorchPlatform();
    final provider = ExecuTorchEngineProvider(platform: platform);
    final model = await provider.createModel(
      spec(),
      const RuntimeConfig(
        modelPath: '/models/llama32.pte',
        maxTokens: 2048,
      ),
    );
    addTearDown(model.close);
    expect(platform.loads, 1);
    expect(model.fileType, edge.ModelFileType.pte);
    expect(model.maxTokens, 2048);
    // The default backend (no preference) is XNNPACK → reported as cpu.
    expect(model.activeBackend, edge.PreferredBackend.cpu);
  });

  test('a gpu preference asks for Vulkan and reports gpu', () async {
    final platform = FakeExecuTorchPlatform();
    final provider = ExecuTorchEngineProvider(platform: platform);
    final model = await provider.createModel(
      spec(),
      const RuntimeConfig(
        modelPath: '/models/llama32.pte',
        maxTokens: 2048,
        preferredBackend: edge.PreferredBackend.gpu,
      ),
    );
    addTearDown(model.close);
    expect(model.activeBackend, edge.PreferredBackend.gpu);
    expect(platform.generateParams, isEmpty);
  });

  test('validation refuses an invalid spec or config before any platform call',
      () async {
    final platform = FakeExecuTorchPlatform();
    final provider = ExecuTorchEngineProvider(platform: platform);

    // Wrong file type.
    await expectLater(
      provider.createModel(
        InferenceModelSpec(
          name: 'm',
          modelSource: kIsWeb
              ? ModelSource.network('https://models.invalid/m.gguf')
              : ModelSource.file('/models/m.gguf'),
          modelType: edge.ModelType.general,
          fileType: edge.ModelFileType.gguf,
        ),
        const RuntimeConfig(modelPath: '/models/m.gguf', maxTokens: 2048),
      ),
      throwsA(isA<UnsupportedError>()),
    );

    // Non-positive context.
    await expectLater(
      provider.createModel(
        spec(),
        const RuntimeConfig(modelPath: '/models/llama32.pte', maxTokens: 0),
      ),
      throwsA(isA<ArgumentError>()),
    );

    // LiteRT-only controls.
    await expectLater(
      provider.createModel(
        spec(),
        const RuntimeConfig(
          modelPath: '/models/llama32.pte',
          maxTokens: 2048,
          activationDataType: edge.ActivationDataType.float16,
        ),
      ),
      throwsA(isA<UnsupportedError>()),
    );

    // LoRA companions.
    await expectLater(
      provider.createModel(
        spec(),
        const RuntimeConfig(
          modelPath: '/models/llama32.pte',
          maxTokens: 2048,
          loraRanks: [4, 8],
        ),
      ),
      throwsA(isA<UnsupportedError>()),
    );

    // Vision/audio.
    await expectLater(
      provider.createModel(
        spec(),
        const RuntimeConfig(
          modelPath: '/models/llama32.pte',
          maxTokens: 2048,
          supportImage: true,
        ),
      ),
      throwsA(isA<UnsupportedError>()),
    );

    // A resolved path that is not a .pte program.
    await expectLater(
      provider.createModel(
        spec(),
        const RuntimeConfig(modelPath: '/models/llama32.bin', maxTokens: 2048),
      ),
      throwsA(isA<ArgumentError>()),
    );

    expect(platform.loads, 0, reason: 'nothing must reach the platform seam');
  });

  test('tool-bearing chats and sessions are refused with a named error',
      () async {
    final platform = FakeExecuTorchPlatform();
    final provider = ExecuTorchEngineProvider(platform: platform);
    final model = await provider.createModel(
      spec(),
      const RuntimeConfig(modelPath: '/models/llama32.pte', maxTokens: 2048),
    );
    addTearDown(model.close);
    await expectLater(
      model.openSession(
        tools: [
          edge.Tool(
            name: 'weather',
            description: 'look up weather',
            parameters: {},
          ),
        ],
      ),
      throwsA(isA<UnsupportedError>()),
    );
    expect(platform.loads, 1);
    expect(platform.generatePrompts, isEmpty);
  });

  test('plain openChat works and renders tool-free turns', () async {
    final platform = FakeExecuTorchPlatform();
    final provider = ExecuTorchEngineProvider(platform: platform);
    final model = await provider.createModel(
      spec(),
      const RuntimeConfig(modelPath: '/models/llama32.pte', maxTokens: 2048),
    );
    addTearDown(model.close);
    final chat = await model.openChat();
    await chat.addQueryChunk(edge.Message(text: 'hi', isUser: true));
    final response = await chat.generateChatResponse();
    expect((response as edge.TextResponse).token, 'Hello world');
    expect(platform.generatePrompts.single, contains('<|start_header_id|>user'));
  });
}
