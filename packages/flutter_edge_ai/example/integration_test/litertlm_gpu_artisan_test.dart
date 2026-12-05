/// GPU_ARTISAN bundles (litert-community's `*-gpu.litertlm`: Gemma 4 E2B,
/// E4B and 26B A4B) through Google's prebuilt LiteRT-LM library, which an app
/// bundles with `hooks: user_defines: litertlm_dart: gpu_artisan: true`.
///
/// The example does not set that define: add it under the example's own
/// `hooks: user_defines: litertlm_dart:` (the example is not a workspace
/// member, so its pubspec is the root that declares them) for the run (and
/// `gpu_artisan_zip:` / `gpu_artisan_ios_zip:` to build offline).
///
/// The model is staged, never downloaded (2-16 GB):
/// - `--dart-define=ARTISAN_MODEL=<absolute path>`, or
/// - `--dart-define=ARTISAN_FILE=<file name>` (default
///   `gemma-4-E2B-it-gpu.litertlm`) in the macOS staging directory
///   (`~/models` or the container Documents, local_model_file_io.dart), the
///   app's Documents directory on iOS, `%USERPROFILE%\models\gpu_artisan` on
///   Windows, `~/models` on Linux and `/data/local/tmp/flutter_gemma_test`
///   on Android.
///
/// Run:
///   flutter test integration_test/litertlm_gpu_artisan_test.dart -d macos \
///     --dart-define=ARTISAN_FILE=gemma-4-E4B-it-gpu.litertlm
///
/// Everything that can fail is inside the test body (AGENTS.md Rule 6b).
library;

import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:litertlm_dart/litertlm_dart.dart' show readBundleInfo;
import 'package:path_provider/path_provider.dart';

import 'local_model_file_io.dart' show macosStagedFilePath;
import 'registry_evidence.dart';

const _model = String.fromEnvironment('ARTISAN_MODEL');
const _file = String.fromEnvironment(
  'ARTISAN_FILE',
  defaultValue: 'gemma-4-E2B-it-gpu.litertlm',
);
const _maxTokens = int.fromEnvironment('MAX_TOKENS', defaultValue: 4096);

/// A MediaPipe `.task` model to run in the same process, before and after
/// the GPU_ARTISAN model (empty: none): on iOS MediaPipe GenAI links its own
/// Abseil, which Google's framework must not bind to.
const _mediaPipeTask = String.fromEnvironment('MEDIAPIPE_TASK');

/// [_mediaPipeTask] as a path: a bare file name is in the app's Documents
/// directory on iOS (staged with `xcrun devicectl device copy to`).
Future<String> _mediaPipeTaskPath() async =>
    Platform.isIOS && !_mediaPipeTask.contains('/')
    ? '${(await getApplicationDocumentsDirectory()).path}/$_mediaPipeTask'
    : _mediaPipeTask;

Future<String> _mediaPipeReply(InferenceModel model) async {
  final session = await model.openSession(topK: 1, maxOutputTokens: 16);
  try {
    await session.addQueryChunk(
      const Message(text: 'Say hello in one word.', isUser: true),
    );
    return await session.getResponse();
  } finally {
    await session.close();
  }
}

Future<String?> _stagedPath() async {
  if (_model.isNotEmpty) return _model;
  if (Platform.isMacOS) return macosStagedFilePath(_file);
  if (Platform.isIOS) {
    return '${(await getApplicationDocumentsDirectory()).path}/$_file';
  }
  if (Platform.isWindows) {
    return '${Platform.environment['USERPROFILE']}\\models\\gpu_artisan\\$_file';
  }
  if (Platform.isLinux) return '${Platform.environment['HOME']}/models/$_file';
  if (Platform.isAndroid) return '/data/local/tmp/flutter_gemma_test/$_file';
  return null;
}

const _weather = Tool(
  name: 'get_weather',
  description: 'Gets the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name.'},
    },
    'required': ['city'],
  },
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a GPU_ARTISAN bundle: text, a tool call, a refused tool '
      'choice', (tester) async {
    await FlutterEdgeAi.initialize(
      inferenceEngines: const [
        LiteRtLmEngine(
          backendFallback: false,
          nativeLogLevel: LiteRtLmLogLevel.warning,
        ),
        if (_mediaPipeTask != '') MediaPipeEngine(),
      ],
    );
    InferenceModel? mediaPipe;
    if (_mediaPipeTask.isNotEmpty) {
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.task,
      ).fromFile(await _mediaPipeTaskPath()).install();
      mediaPipe = await FlutterEdgeAi.getActiveModel(
        maxTokens: 1024,
        preferredBackend: PreferredBackend.cpu,
      );
      final reply = await _mediaPipeReply(mediaPipe);
      print('[artisan] mediapipe before: ${reply.trim()}');
      expect(reply.trim(), isNotEmpty);
    }
    final path = await _stagedPath();
    expect(
      path != null && File(path).existsSync(),
      isTrue,
      reason:
          'stage $_file (or pass --dart-define=ARTISAN_MODEL=<path>); '
          'looked at $path',
    );
    // A GPU_ARTISAN bundle: its text model is the artisan decoder, which
    // loads only through Google's library.
    final gpuArtisan =
        (await readBundleInfo(
          path!,
        )).sectionOf('tf_lite_artisan_text_decoder') !=
        null;
    expect(gpuArtisan, isTrue, reason: '$path is not a GPU_ARTISAN bundle');
    final spec = (await FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromFile(path).install(activate: false)).spec;
    final sw = Stopwatch()..start();
    final model = await FlutterEdgeAi.openModel(
      spec,
      maxTokens: _maxTokens,
      preferredBackend: PreferredBackend.gpu,
    );
    print(
      '[artisan] ${path.split(Platform.pathSeparator).last} opened in ${sw.elapsedMilliseconds} ms on '
      '${model.activeBackend?.name}',
    );
    try {
      expect(model.activeBackend, PreferredBackend.gpu);
      final installed = await FlutterEdgeAi.getModelPath(
        spec.files.first.filename,
      );

      // Text.
      final session = await model.openSession(topK: 1, maxOutputTokens: 32);
      try {
        await session.addQueryChunk(
          const Message(
            text: 'What is the capital of France? Answer with one word.',
            isUser: true,
          ),
        );
        final reply = await session.getResponse();
        print('[artisan] text: ${reply.trim()}');
        expect(reply.toLowerCase(), contains('paris'));
      } finally {
        await session.close();
      }
      await recordEvidence(
        path: installed,
        backend: model.activeBackend,
        check: 'text',
      );

      // A tool call, with the tool choice left to the model.
      final chat = await model.openChat(
        tools: const [_weather],
        supportsFunctionCalls: true,
        topK: 1,
      );
      await chat.addQueryChunk(
        const Message(
          text: 'What is the weather in Paris right now?',
          isUser: true,
        ),
      );
      final ModelResponse response;
      try {
        response = await chat.generateChatResponse();
      } finally {
        await chat.close();
      }
      print('[artisan] tools: $response');
      expect(response, isA<FunctionCallResponse>());
      final call = response as FunctionCallResponse;
      expect(call.name, 'get_weather');
      expect('${call.args['city']}'.toLowerCase(), contains('paris'));
      await recordEvidence(
        path: installed,
        backend: model.activeBackend,
        check: 'tool call',
      );

      // Google's library refuses every tool choice but auto: refused by
      // name before anything is sent.
      Object? refusal;
      InferenceChat? required;
      try {
        required = await model.openChat(
          tools: const [_weather],
          supportsFunctionCalls: true,
          toolChoice: ToolChoice.required,
        );
        await required.addQueryChunk(
          const Message(text: 'Weather in Rome?', isUser: true),
        );
        await required.generateChatResponse();
      } catch (e) {
        refusal = e;
      } finally {
        await required?.close();
      }
      print('[artisan] required: $refusal');
      expect('$refusal', contains('GPU_ARTISAN'));

      if (mediaPipe != null) {
        final reply = await _mediaPipeReply(mediaPipe);
        print('[artisan] mediapipe after: ${reply.trim()}');
        expect(reply.trim(), isNotEmpty);
      }
    } finally {
      await model.close();
      await mediaPipe?.close();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}
