import 'package:flutter_edge_ai/flutter_edge_ai.dart' show InferenceChat;
import 'package:flutter_edge_ai_agent/flutter_edge_ai_agent.dart';
import 'package:flutter_edge_ai_agent_example/main.dart';
import 'package:flutter_test/flutter_test.dart';

/// A chat with no model behind it: the page only has to mount the view.
class _NoModelChat extends InferenceChat {
  _NoModelChat() : super(sessionCreator: null, maxTokens: 1024);

  @override
  Future<void> initSession() async {}

  @override
  Future<void> close() async {}
}

void main() {
  testWidgets('shows the status, then the agent chat', (tester) async {
    final session = AgentSession(
      chat: _NoModelChat(),
      registry: SkillRegistry(),
      executors: [TextSkillExecutor()],
    );
    addTearDown(session.close);

    await tester.pumpWidget(
      AgentExampleApp(
        openSession: (onStatus) async {
          onStatus('Loading the model…');
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return session;
        },
      ),
    );
    await tester.pump();
    expect(find.text('Loading the model…'), findsOneWidget);

    await tester.pumpAndSettle(const Duration(milliseconds: 20));
    expect(tester.takeException(), isNull);
    expect(find.byType(AgentChatView), findsOneWidget);
    expect(find.byTooltip('Skills'), findsOneWidget);
  });
}
