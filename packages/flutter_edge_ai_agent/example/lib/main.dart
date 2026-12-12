import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_agent/flutter_edge_ai_agent.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:material_ui/material_ui.dart';

/// An on-device agent: Gemma 4 E2B (2.6 GB, downloaded on first start) picks
/// one of the package's bundled skills and runs it, in [AgentChatView].
///
/// Try "What time is it?", "Calculate the hash of hello" or "Let's play the
/// kitchen adventure".
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);
  runApp(const AgentExampleApp());
}

/// Builds the agent session the page shows.
typedef OpenAgentSession = Future<AgentSession> Function(
  void Function(String status) onStatus,
);

class AgentExampleApp extends StatelessWidget {
  const AgentExampleApp({super.key, this.openSession = openGemmaAgent});

  final OpenAgentSession openSession;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Agent skills',
      theme: ThemeData(colorSchemeSeed: Colors.indigo),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
      ),
      home: AgentPage(openSession: openSession),
    );
  }
}

/// Installs Gemma 4 E2B (once), loads it and the bundled skills, and opens an
/// agent session over them.
Future<AgentSession> openGemmaAgent(
  void Function(String status) onStatus,
) async {
  onStatus('Downloading Gemma 4 E2B…');
  await FlutterEdgeAi.installModelFromCatalog(
        LiteRtLmModels.gemma4E2bIt.generic,
      )
      .withProgress((percent) => onStatus('Downloading Gemma 4 E2B: $percent%'))
      .install();

  onStatus('Loading the model…');
  final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);

  onStatus('Loading the skills…');
  final source = AssetSkillSource();
  final registry = SkillRegistry()..addAll(await source.load(), selected: true);
  return AgentSession.fromModel(
    model,
    registry: registry,
    executors: [
      TextSkillExecutor(),
      JsSkillExecutor(sourceFor: source.jsSkillSourceFor),
      NativeIntentExecutor(),
    ],
  );
}

class AgentPage extends StatefulWidget {
  const AgentPage({super.key, required this.openSession});

  final OpenAgentSession openSession;

  @override
  State<AgentPage> createState() => _AgentPageState();
}

class _AgentPageState extends State<AgentPage> {
  AgentSession? _session;
  String _status = 'Starting…';
  String? _error;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      final session = await widget.openSession((status) {
        if (mounted) setState(() => _status = status);
      });
      if (_disposed) {
        await session.close();
        return;
      }
      setState(() => _session = session);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    // The session owns its chat; the model stays with core, which closes it.
    _session?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Agent skills'),
        actions: [
          if (session != null)
            IconButton(
              icon: const Icon(Icons.tune),
              tooltip: 'Skills',
              onPressed: () => SkillManagerView.showAdaptive(
                context,
                registry: session.registry,
                secretStore: session.secretStore,
              ),
            ),
        ],
      ),
      body: switch ((session, _error)) {
        (final AgentSession session, _) => AgentChatView(session: session),
        (_, final String error) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('Could not start the agent: $error'),
          ),
        ),
        _ => Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(_status),
            ],
          ),
        ),
      },
    );
  }
}
