// Shared helpers for genkit_flutter_edge_ai integration tests.
// Not a test file — imported by *_test.dart files.

import 'package:flutter/foundation.dart' show kIsWeb, debugPrint;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:integration_test/integration_test.dart';

/// Call once in main() of each test file.
void initIntegrationTest() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
}

/// Initialize flutter_edge_ai with the opt-in engines/backends the tests need.
///
/// flutter_gemma 1.0.0 split engines and embedding backends into separate
/// packages; core registers none by default, so tests must register the
/// providers explicitly before installing or running any model.
Future<void> initializeGemmaForTest() async {
  await FlutterEdgeAi.initialize(
    // The web model is 2.34 GB, past the 2 GiB a cacheApi install takes;
    // ignored natively.
    webStorageMode: WebStorageMode.streaming,
    inferenceEngines: const [LiteRtLmEngine()],
    embeddingBackends: const [LiteRtEmbeddingBackend()],
    embeddingTokenizers: const [GemmaEmbeddingTokenizers()],
  );
}

/// Gemma 4 E2B's GPU export, the web build the registry pins
/// (`gemma-4-e2b-it/web-gpu`): FunctionGemma's native export does not run on
/// the web.
const _webUrl =
    'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/cccc664ea93091c52eeb7867ad4e5466357e14f3/gemma-4-E2B-it-gpu.litertlm';

/// Model URL for FunctionGemma 270M IT (284MB, no auth required).
const _litertlmUrl =
    'https://huggingface.co/sasha-denisov/function-gemma-270M-it/resolve/main/functiongemma-270M-it.litertlm';

/// Canonical model name used across all integration tests.
const kTestModelName = 'function-gemma-270m-it';

/// Timeout for a single inference call.
const kInferenceTimeout = Duration(minutes: 5);

/// Timeout for model download + install: the web model is Gemma 4 E2B's
/// GPU export (2.34 GB).
const kInstallTimeout = Duration(minutes: 20);

/// Platform-aware model configuration for integration tests.
class TestModelConfig {
  final String url;
  final String filename;
  final ModelFileType fileType;
  final ModelType modelType;

  const TestModelConfig({
    required this.url,
    required this.filename,
    required this.fileType,
    this.modelType = ModelType.functionGemma,
  });

  /// Default config for current platform: FunctionGemma's .litertlm
  /// natively, Gemma 4 E2B's GPU export on the web.
  static TestModelConfig forCurrentPlatform() =>
      kIsWeb ? webConfig : litertlmConfig;

  /// LiteRT-LM on the web (.litertlm, GPU export)
  static const webConfig = TestModelConfig(
    url: _webUrl,
    filename: 'gemma-4-E2B-it-gpu.litertlm',
    fileType: ModelFileType.litertlm,
    modelType: ModelType.gemma4,
  );

  /// LiteRT-LM engine (.litertlm)
  static const litertlmConfig = TestModelConfig(
    url: _litertlmUrl,
    filename: 'functiongemma-270M-it.litertlm',
    fileType: ModelFileType.litertlm,
  );

  /// All engine configs to test on current platform.
  static List<({TestModelConfig config, String label})>
  allForCurrentPlatform() => [
    (config: forCurrentPlatform(), label: 'default engine'),
  ];
}

/// Idempotent model installation — skips download if already active.
Future<void> ensureModelInstalled([TestModelConfig? config]) async {
  config ??= TestModelConfig.forCurrentPlatform();

  if (FlutterEdgeAi.hasActiveModel()) {
    debugPrint('[Test] Active model found, skipping download');
    return;
  }

  await forceInstallModel(config);
}

/// Force install a specific model config (always installs, even if another model is active).
Future<void> forceInstallModel(TestModelConfig config) async {
  debugPrint('[Test] Installing model: ${config.filename} from ${config.url}');

  await FlutterEdgeAi.installModel(
        modelType: config.modelType,
        fileType: config.fileType,
      )
      .fromNetwork(config.url)
      .withProgress(
        (progress) => debugPrint('[Test] Download progress: $progress%'),
      )
      .install();

  debugPrint('[Test] Model installed successfully');
}

/// Creates a fully configured [Genkit] instance for integration tests, over
/// the real core: the model loader loads the active model with [maxTokens]
/// (its context window). No fakes.
Genkit createTestGenkit({int maxTokens = 1024}) => Genkit(
  plugins: [
    flutterEdgeAi(
      model: () => FlutterEdgeAi.getActiveModel(maxTokens: maxTokens),
    ),
  ],
);

/// Creates a [Genkit] instance with the model and the embedder: the same
/// plugin, every role is there.
Genkit createTestGenkitWithEmbedder() => createTestGenkit();

/// Convenience [ModelRef] for the test model.
final testModelRef = flutterEdgeAi.model();

/// Convenience [EmbedderRef] for the test embedder.
final testEmbedderRef = flutterEdgeAi.embedder();
