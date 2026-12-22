# Example

Register the engine, install the OS model for this platform, make sure it is
ready, then use it like any other flutter_edge_ai model. See the
[README](../README.md) for platform setup and the feature matrix.

```dart
import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterEdgeAi.initialize(
    inferenceEngines: const [BuiltInAiEngine()],
  );

  // Null on Linux and Fuchsia: there is no OS model to install there.
  final spec = BuiltInAiModels.forCurrentPlatform;
  if (spec == null) return;

  // Built-in models have no file: installing records the identity.
  await FlutterEdgeAi.installModel(
    modelType: ModelType.general,
    fileType: ModelFileType.builtIn,
  ).fromBundled(spec.name).install();

  // Drives the OS download the first time (ask the user first). This
  // straight-line main is for native platforms: on the web, call
  // ensureReady() from a tap handler, or the browser refuses the download.
  await BuiltInAi.ensureReady(
    onProgress: (percent) => debugPrint('Preparing built-in AI: $percent%'),
  );

  final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
  final session = await model.openSession();
  await session.addQueryChunk(const Message(text: 'Hello!', isUser: true));
  final response = await session.getResponse();
  debugPrint(response);
  await session.close();
  await model.close();
}
```
