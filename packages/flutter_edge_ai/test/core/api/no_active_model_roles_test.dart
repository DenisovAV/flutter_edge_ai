// Every role says "nothing is active" with the same type: NoActiveModelError,
// a StateError, so code catching StateError still catches it. Up to 2.9.0
// only chat and the embedder did; speech recognition, speech synthesis, image
// generation and decision threw a plain StateError.
//
// Through the real facade and the mobile and desktop shells; nothing is
// installed.
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/desktop/flutter_edge_ai_desktop.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A [NoActiveModelError] whose message names [role].
Matcher _noActive(String role) => throwsA(
  allOf(
    isA<NoActiveModelError>(),
    isA<StateError>(),
    predicate<StateError>(
      (e) => e.message.contains(role),
      'names the role "$role"',
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fea_no_active_');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
  });

  tearDown(() async {
    ServiceRegistry.reset();
    if (await root.exists()) await root.delete(recursive: true);
  });

  void withShell(FlutterEdgeAiPlugin shell) {
    final previous = FlutterEdgeAiPlugin.instance;
    FlutterEdgeAiPlugin.instance = shell;
    addTearDown(() => FlutterEdgeAiPlugin.instance = previous);
  }

  for (final (name, shell) in <(String, FlutterEdgeAiPlugin Function())>[
    ('mobile', FlutterEdgeAiMobile.new),
    ('desktop', () => FlutterEdgeAiDesktop.instance),
  ]) {
    group('$name shell', () {
      setUp(() => withShell(shell()));

      test('speech recognition', () async {
        await expectLater(FlutterEdgeAi.getActiveStt(), _noActive('STT'));
        await expectLater(
          FlutterEdgeAiPlugin.instance.createSttModel(),
          _noActive('STT'),
        );
      });

      test('speech synthesis', () async {
        await expectLater(FlutterEdgeAi.getActiveTts(), _noActive('TTS'));
        await expectLater(
          FlutterEdgeAiPlugin.instance.createTtsModel(),
          _noActive('TTS'),
        );
      });

      test('image generation', () async {
        await expectLater(
          FlutterEdgeAi.getActiveImageGenerator(),
          _noActive('image generator'),
        );
      });

      test('decision', () async {
        await expectLater(
          FlutterEdgeAi.getActiveDecisionModel(),
          _noActive('decision model'),
        );
      });
    });
  }
}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
