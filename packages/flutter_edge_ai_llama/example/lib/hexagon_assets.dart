import 'package:flutter/services.dart';

const _channel = MethodChannel('flutter_edge_ai_llama_demo/hexagon');

/// Extracts the Hexagon DSP skeletons this APK packages (see
/// `android/app/build.gradle.kts`, `stageHexagonAssets<Variant>`) and returns
/// their directory, for `LlamaEngineProvider(hexagonAssetsDir:)`. Android
/// only; a build without them fails with a [PlatformException].
Future<String> prepareHexagonAssets() async {
  final dir = await _channel.invokeMethod<String>('prepareHexagonAssets');
  if (dir == null || dir.isEmpty) {
    throw PlatformException(
      code: 'hexagon_assets_unavailable',
      message: 'The host returned no Hexagon assets directory.',
    );
  }
  return dir;
}
