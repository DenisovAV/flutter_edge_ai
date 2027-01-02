import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/chat_message.dart';
import 'package:flutter_edge_ai_example/thinking_widget.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const content =
      '# Plan\n\n- **add** the minutes\n- use `a + b`\n\n> a quote\n\n'
      '![a chart](https://example.com/x.png)\n\n| col |\n|---|\n| cell |';

  final blocks = <String, Widget>{
    'the finished block': const ThinkingWidget(
      thinking: ThinkingResponse(content),
      isExpanded: true,
    ),
    'the streaming block': const StreamingThinkingWidget(
      content: content,
      isExpanded: true,
    ),
  };

  for (final MapEntry(key: name, value: block) in blocks.entries) {
    testWidgets('$name renders markdown', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: block)),
        ),
      );

      final styles = <String, TextStyle?>{};
      for (final text in tester.widgetList<RichText>(find.byType(RichText))) {
        void collect(InlineSpan span, TextStyle? inherited) {
          if (span is! TextSpan) return;
          final style = inherited?.merge(span.style) ?? span.style;
          if (span.text case final value?) styles[value] = style;
          for (final child in span.children ?? const <InlineSpan>[]) {
            collect(child, style);
          }
        }

        collect(text.text, null);
      }

      for (final text in ['Plan', ' the minutes', 'a quote', 'col', 'cell']) {
        expect(styles[text]?.fontSize, isNotNull, reason: text);
      }
      expect(find.byType(Image), findsNothing);
      expect(find.text('a chart'), findsOneWidget);
      expect(styles['col']?.fontSize, styles['cell']?.fontSize);
      expect(styles['col']?.color, styles['cell']?.color);
      expect(styles.keys.join(), isNot(contains('*')));
      expect(styles.keys.join(), isNot(contains('`')));
      expect(styles['add']?.fontWeight, FontWeight.bold);
      expect(styles['a + b']?.fontFamily, 'monospace');
      expect(styles[' the minutes']?.fontFamily, isNot('monospace'));
      expect(styles['Plan']?.fontSize, styles[' the minutes']?.fontSize);

      final lightBlue = Colors.blue.shade100;
      final backgrounds = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((box) => box.decoration)
          .whereType<BoxDecoration>()
          .map((decoration) => decoration.color?.toARGB32());
      expect(backgrounds, isNot(contains(lightBlue.toARGB32())));
    });
  }

  testWidgets('a growing thought is rendered again', (tester) async {
    Future<void> pump(String content, {bool isExpanded = true}) =>
        tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StreamingThinkingWidget(
                content: content,
                isExpanded: isExpanded,
              ),
            ),
          ),
        );

    await pump('use **bo');
    expect(find.text('use **bo'), findsOneWidget);
    await pump('use **bold**');
    expect(find.text('use **bo'), findsNothing);
    expect(find.text('use bold'), findsOneWidget);
    await pump('use **bold**', isExpanded: false);
    expect(find.text('use bold'), findsNothing);
  });

  testWidgets('a reply does not load an image', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ChatMessageWidget(
            message: Message(text: '![a chart](https://example.com/x.png)'),
          ),
        ),
      ),
    );
    expect(find.text('a chart'), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is Image && w.image is NetworkImage),
      findsNothing,
    );
  });
}
