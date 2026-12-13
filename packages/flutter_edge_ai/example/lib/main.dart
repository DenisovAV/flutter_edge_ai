// The bridge below takes the legacy libraries' English localizations; both
// libraries are deprecated from Flutter 3.50.
// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart'
    as legacy_cupertino
    show DefaultCupertinoLocalizations;
// ignore: deprecated_member_use
import 'package:flutter/material.dart'
    as legacy
    show DefaultMaterialLocalizations;
import 'package:flutter_edge_ai_example/gemma_bootstrap.dart';
import 'package:flutter_edge_ai_example/home_screen.dart';
import 'package:material_ui/material_ui.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize inference, embedding, speech, and skill runtimes. The RAG demo
  // owns its indexes independently and can switch storage without resetting
  // these core services.
  await bootstrapGemma();

  runApp(const ChatApp());
}

class ChatApp extends StatelessWidget {
  const ChatApp({super.key, this.debugBanner = true});

  /// Whether the DEBUG ribbon shows in debug builds; the Multimodal RAG demo
  /// recording turns it off.
  final bool debugBanner;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Flutter Edge AI Example',
      debugShowCheckedModeBanner: debugBanner,
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: Colors.white),
          bodyMedium: TextStyle(color: Colors.white),
        ),
      ),
      themeMode: ThemeMode.dark,
      // flutter_markdown (chat replies) is built on package:flutter/material.dart,
      // whose Theme and MaterialLocalizations are separate types from
      // material_ui's, and takes its heading, link and list styles from that
      // Theme. The bridge gives it both, here above the Navigator. Remove the
      // bridge once it no longer depends on package:flutter/material.dart (the
      // agent's widgets are on material_ui since flutter_edge_ai_agent 0.5.0).
      // The app is English only: the bridge's default, every locale of
      // flutter_localizations, adds about 250 KB to the web build.
      builder: (context, child) =>
          // ignore: deprecated_member_use
          MaterialUiCompatibilityBridge(
            delegates: const [
              legacy.DefaultMaterialLocalizations.delegate,
              legacy_cupertino.DefaultCupertinoLocalizations.delegate,
              DefaultWidgetsLocalizations.delegate,
            ],
            child: child!,
          ),
      home: const SafeArea(child: HomeScreen()),
    );
  }
}
