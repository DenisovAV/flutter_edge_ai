// The agent's widgets are built on package:material_ui. Every case runs in a
// material_ui app, in one with MaterialUiCompatibilityBridge (the example's
// setup) and in an app built on package:flutter/material.dart, which only the
// tests import.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/material.dart' as legacy;
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show FunctionCallResponse, InferenceChat, Message, ModelResponse;
import 'package:flutter_edge_ai_agent/flutter_edge_ai_agent.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    as legacy_l10n;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/noop_session.dart';

/// Minimal [InferenceChat] so an [AgentSession] (and thus [AgentChatView]) can
/// be constructed without a real model — mirrors `agent_session_test.dart`.
class _FakeChat extends InferenceChat {
  _FakeChat({super.turnHooks}) : super(sessionCreator: null, maxTokens: 1024);

  @override
  Future<void> initSession() async {}

  @override
  Future<void> close() async {}
}

/// A [_FakeChat] whose generations follow a script, one list of responses per
/// generation, so [AgentChatView] can be driven through a whole turn.
class _ScriptedChat extends _FakeChat {
  _ScriptedChat(List<List<ModelResponse>> generations)
    : super(turnHooks: ScriptedTurnHooks(_inOrder(generations))) {
    session = NoopSession();
  }

  static Stream<ModelResponse> Function() _inOrder(
    List<List<ModelResponse>> generations,
  ) {
    var next = 0;
    return () => Stream.fromIterable(generations[next++]);
  }

  @override
  Future<void> addQueryChunk(
    Message message, [
    bool noTool = false,
    bool prefix = false,
  ]) async {}
}

/// A `SkillExecutor` handling every skill so the session resolves an executor
/// at construction (the loop is built eagerly).
class _FakeExecutor extends SkillExecutor {
  @override
  String get name => 'fake';

  @override
  bool canExecuteSkill(Skill skill) => true;

  @override
  Future<SkillResult> execute(Skill skill, String dataJson, {String? secret}) =>
      Future.value(const TextResult('ok'));
}

/// A client whose connect fails once [gate] completes.
class _GatedClient extends McpClient {
  _GatedClient(McpServerConfig config, this.gate) : super(config: config);

  final Future<void> gate;

  @override
  Future<McpServerConfig> connect() async {
    await gate;
    throw McpException('offline');
  }
}

class _Slow {
  const _Slow();
}

/// An app's own localizations that load asynchronously.
class _SlowDelegate extends LocalizationsDelegate<_Slow> {
  const _SlowDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<_Slow> load(Locale locale) =>
      Future.delayed(const Duration(milliseconds: 100), () => const _Slow());

  @override
  bool shouldReload(_SlowDelegate old) => false;
}

/// A 1x1 transparent PNG used to smoke-test [ImageResult] rendering.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQAY3Y2wAAAAAElFTkSuQmCC',
);

Skill _skill(
  String name, {
  SkillType type = SkillType.textOnly,
  bool requireSecret = false,
}) => Skill(
  name: name,
  description: 'desc for $name',
  instructions: 'do the thing',
  type: type,
  metadata: SkillMetadata(
    requireSecret: requireSecret,
    secretDescription: requireSecret ? 'paste your key' : null,
  ),
);

AgentSession _session([InferenceChat? chat]) => AgentSession(
  chat: chat ?? _FakeChat(),
  registry: SkillRegistry()..add(_skill('alpha'), selected: true),
  executors: [_FakeExecutor()],
);

/// The kind of app hosting the widgets.
enum _Host {
  materialUi('material_ui app'),
  bridged('material_ui app with MaterialUiCompatibilityBridge'),
  legacy('flutter/material.dart app');

  const _Host(this.label);

  final String label;

  /// Whether the host's messenger is material_ui's, so errors are snack bars.
  bool get hasMaterialUiMessenger => this != _Host.legacy;
}

Widget _app(_Host host, Widget body, {ThemeData? theme}) => switch (host) {
  _Host.materialUi => MaterialApp(
    theme: theme,
    home: Scaffold(body: body),
  ),
  _Host.bridged => MaterialApp(
    theme: theme,
    builder: (context, child) => MaterialUiCompatibilityBridge(child: child!),
    home: Scaffold(body: body),
  ),
  _Host.legacy => legacy.MaterialApp(home: legacy.Scaffold(body: body)),
};

/// A German app on package:flutter/material.dart, with that library's
/// localizations for every locale it supports.
Widget _germanLegacyApp(Widget body) => legacy.MaterialApp(
  locale: const Locale('de'),
  supportedLocales: const [Locale('de'), Locale('en')],
  localizationsDelegates: const [
    legacy_l10n.GlobalMaterialLocalizations.delegate,
    legacy_l10n.GlobalWidgetsLocalizations.delegate,
    legacy_l10n.GlobalCupertinoLocalizations.delegate,
  ],
  home: legacy.Scaffold(body: body),
);

const _anchor = Key('anchor');

/// The app's own context, below its Scaffold: what an app passes to the
/// static `show` helpers.
BuildContext _appContext(WidgetTester tester) =>
    tester.element(find.byKey(_anchor));

void _setWindowWidth(WidgetTester tester, double width) {
  tester.view.physicalSize = Size(width, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void _expectError(WidgetTester tester, _Host host, String text) {
  expect(tester.takeException(), isNull);
  expect(find.textContaining(text), findsOneWidget);
  if (host.hasMaterialUiMessenger) {
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  } else {
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  }
}

void main() {
  for (final host in _Host.values) {
    group('in a ${host.label}', () => _cases(host));
  }

  group('in a German flutter/material.dart app', () {
    testWidgets('a static helper opens its dialog from the app context', (
      tester,
    ) async {
      await tester.pumpWidget(_germanLegacyApp(const SizedBox(key: _anchor)));
      final agreed = AddSkillDisclaimerDialog.show(_appContext(tester));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      expect(await agreed, isTrue);
    });

    testWidgets('the manager opens as a bottom sheet', (tester) async {
      _setWindowWidth(tester, 400);
      await tester.pumpWidget(_germanLegacyApp(const SizedBox(key: _anchor)));
      unawaited(
        SkillManagerView.showAdaptive(
          _appContext(tester),
          registry: SkillRegistry()..add(_skill('alpha')),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('alpha'), findsOneWidget);
    });

    testWidgets('a long press on the chat field shows the selection toolbar', (
      tester,
    ) async {
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(_germanLegacyApp(AgentChatView(session: s)));
      await tester.enterText(find.byType(TextField), 'hello world');
      await tester.pump();
      await tester.longPress(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
      expect(find.text('Select all'), findsOneWidget);
    });
    testWidgets('a long press on a text result shows the selection toolbar', (
      tester,
    ) async {
      await tester.pumpWidget(
        _germanLegacyApp(
          const SkillResultView(result: TextResult('hello world')),
        ),
      );
      await tester.longPress(find.text('hello world'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
      expect(find.text('Copy'), findsOneWidget);
    });

    testWidgets('a skill\'s popup menu opens', (tester) async {
      final registry = SkillRegistry()..add(_skill('alpha'));
      await tester.pumpWidget(
        _germanLegacyApp(SkillManagerView(registry: registry)),
      );
      await tester.tap(find.byTooltip('Skill actions'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Remove skill'), findsOneWidget);
    });
  });

  group('context menu on Apple platforms', () {
    final apple = TargetPlatformVariant(const {
      TargetPlatform.iOS,
      TargetPlatform.macOS,
    });
    // material_ui's English labels, whatever the platform.
    final englishLabel = find.descendant(
      of: find.byType(AdaptiveTextSelectionToolbar),
      matching: find.byWidgetPredicate(
        (w) => w is Text && const {'Paste', 'Select all'}.contains(w.data),
      ),
    );

    // So the toolbar offers Paste on every platform (macOS shows no other
    // button for a long press or a click).
    void clipboardHasText(WidgetTester tester) {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
          'Clipboard.hasStrings' => {'value': true},
          _ => null,
        },
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
    }

    for (final host in [_Host.legacy, _Host.materialUi]) {
      testWidgets('${host.label}: long press on the chat field', (
        tester,
      ) async {
        clipboardHasText(tester);
        final s = _session();
        addTearDown(s.close);
        await tester.pumpWidget(_app(host, AgentChatView(session: s)));
        await tester.enterText(find.byType(TextField), 'hello world');
        await tester.pump();
        await tester.longPress(find.byType(TextField));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
        expect(find.byType(ErrorWidget), findsNothing);
        expect(englishLabel, findsWidgets);
        // cupertino_ui's label, not material_ui's.
        expect(find.text('Select All'), findsNothing);
      }, variant: apple);

      testWidgets('${host.label}: long press on a text result', (tester) async {
        await tester.pumpWidget(
          _app(host, const SkillResultView(result: TextResult('hello world'))),
        );
        await tester.longPress(find.text('hello world'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
        expect(find.byType(ErrorWidget), findsNothing);
      }, variant: apple);
    }

    testWidgets('right click on the chat field', (tester) async {
      clipboardHasText(tester);
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(_app(_Host.legacy, AgentChatView(session: s)));
      await tester.enterText(find.byType(TextField), 'hello world');
      await tester.pump();
      await tester.tapAt(
        tester.getCenter(find.byType(TextField)),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(englishLabel, findsWidgets);
    }, variant: TargetPlatformVariant.desktop());

    testWidgets('iOS with a system menu shows it', (tester) async {
      final s = _session();
      addTearDown(s.close);
      // As the engine reports it on iOS 16 and later; MaterialApp's own
      // MediaQuery takes the platform values from the one above it.
      await tester.pumpWidget(
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(supportsShowingSystemContextMenu: true),
            child: _app(_Host.legacy, AgentChatView(session: s)),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'hello world');
      await tester.pump();
      await tester.longPress(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SystemContextMenu), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  group('a failed add without a material_ui Scaffold shows a dialog', () {
    SkillManagerView failing() => SkillManagerView(
      registry: SkillRegistry(),
      onImport: () async => throw StateError('no file'),
    );

    Future<void> failImport(WidgetTester tester) async {
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.textContaining('Could not add skill'), findsOneWidget);
    }

    testWidgets('a material_ui app with a flutter/material.dart Scaffold', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(home: legacy.Scaffold(body: failing())),
      );
      await failImport(tester);
    });

    testWidgets('a material_ui app with the view as its home', (tester) async {
      await tester.pumpWidget(MaterialApp(home: failing()));
      await failImport(tester);
    });

    testWidgets('a page without a Scaffold above one with it', (tester) async {
      await tester.pumpWidget(
        _app(_Host.materialUi, const SizedBox(key: _anchor)),
      );
      unawaited(
        Navigator.of(_appContext(tester))
            .push(PageRouteBuilder<void>(pageBuilder: (_, _, _) => failing())),
      );
      await tester.pumpAndSettle();
      await failImport(tester);
    });
  });

  group('barrier colour follows the theme', () {
    for (final m3 in [true, false]) {
      final expected = m3
          // material_ui's own value: scrim.withOpacity(0.32).
          ? ThemeData().colorScheme.scrim.withAlpha(82)
          : Colors.black54;
      final kind = m3 ? 'Material 3' : 'Material 2';

      testWidgets('$kind dialog', (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(useMaterial3: m3),
            home: const Scaffold(body: SizedBox(key: _anchor)),
          ),
        );
        unawaited(AddSkillDisclaimerDialog.show(_appContext(tester)));
        await tester.pumpAndSettle();
        expect(
          tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color,
          expected,
        );
      });

      testWidgets('$kind bottom sheet', (tester) async {
        _setWindowWidth(tester, 400);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(useMaterial3: m3),
            home: const Scaffold(body: SizedBox(key: _anchor)),
          ),
        );
        unawaited(
          SkillManagerView.showAdaptive(
            _appContext(tester),
            registry: SkillRegistry(),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<ModalBarrier>(find.byType(ModalBarrier).last).color,
          expected,
        );
      });
    }
  });

  testWidgets('a flutter/material.dart app with an asynchronous delegate '
      'shows a view on its first frame', (tester) async {
    final show = ValueNotifier(false);
    addTearDown(show.dispose);
    await tester.pumpWidget(
      legacy.MaterialApp(
        localizationsDelegates: const [
          _SlowDelegate(),
          legacy.DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
        ],
        home: legacy.Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: show,
            builder: (context, visible, _) => visible
                ? SkillManagerView(registry: SkillRegistry())
                : const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200)); // the app loads
    show.value = true;
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('No skills yet'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('the app\'s localizations reach its widget inside the agent\'s', (
    tester,
  ) async {
    await tester.pumpWidget(
      legacy.MaterialApp(
        localizationsDelegates: const [
          _SlowDelegate(),
          legacy.DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
        ],
        home: legacy.Scaffold(
          body: SkillResultView(
            result: WidgetResult(
              Builder(
                builder: (context) => Text(
                  'app strings: ${Localizations.of<_Slow>(context, _Slow) != null}',
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('app strings: true'), findsOneWidget);
  });

  group('delta review', () {
    testWidgets('iOS system menu with no Localizations above', (tester) async {
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData.fromView(tester.view)
                .copyWith(supportsShowingSystemContextMenu: true),
            child: Overlay(
              initialEntries: [
                OverlayEntry(builder: (_) => AgentChatView(session: s)),
              ],
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'hello world');
      await tester.pump();
      await tester.longPress(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SystemContextMenu), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    Future<void> failImport(WidgetTester tester) async {
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    }

    SkillManagerView failing() => SkillManagerView(
      registry: SkillRegistry(),
      onImport: () async => throw StateError('no file'),
    );

    testWidgets('a failed add in an open drawer shows a dialog', (
      tester,
    ) async {
      final scaffold = GlobalKey<ScaffoldState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            key: scaffold,
            drawer: Drawer(child: failing()),
            body: const SizedBox(),
          ),
        ),
      );
      scaffold.currentState!.openDrawer();
      await tester.pumpAndSettle();
      await failImport(tester);
    });

    testWidgets('a failed add under a messenger below the Scaffold shows a '
        'dialog', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ScaffoldMessenger(child: failing())),
        ),
      );
      await failImport(tester);
    });

    testWidgets('a right-to-left app keeps its direction', (tester) async {
      await tester.pumpWidget(
        legacy.MaterialApp(
          builder: (context, child) =>
              Directionality(textDirection: TextDirection.rtl, child: child!),
          home: legacy.Scaffold(
            body: SkillManagerView(registry: SkillRegistry()),
          ),
        ),
      );
      expect(
        Directionality.of(tester.element(find.textContaining('No skills yet'))),
        TextDirection.rtl,
      );
    });

    testWidgets('a locale override inside the agent\'s widgets loads', (
      tester,
    ) async {
      await tester.pumpWidget(
        legacy.MaterialApp(
          supportedLocales: const [Locale('en'), Locale('de')],
          localizationsDelegates: const [
            legacy_l10n.GlobalMaterialLocalizations.delegate,
            legacy_l10n.GlobalWidgetsLocalizations.delegate,
            legacy_l10n.GlobalCupertinoLocalizations.delegate,
          ],
          home: legacy.Scaffold(
            body: SkillResultView(
              result: WidgetResult(
                Builder(
                  builder: (context) => Localizations.override(
                    context: context,
                    locale: const Locale('de'),
                    child: Builder(
                      builder: (context) => Text(
                        legacy.MaterialLocalizations.of(context)
                            .cancelButtonLabel,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Abbrechen'), findsOneWidget);
    });
  });

  group('theme', () {
    testWidgets('a material_ui app\'s theme reaches the widgets', (
      tester,
    ) async {
      final theme = ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.green),
      );
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(
        _app(_Host.materialUi, AgentChatView(session: s), theme: theme),
      );
      final scheme = Theme.of(tester.element(find.byType(TextField)))
          .colorScheme;
      expect(scheme.error, theme.colorScheme.error);
      expect(scheme.primary, theme.colorScheme.primary);
    });

    for (final brightness in Brightness.values) {
      testWidgets('a flutter/material.dart app gets the platform brightness '
          '(${brightness.name})', (tester) async {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        final s = _session();
        addTearDown(s.close);
        await tester.pumpWidget(_app(_Host.legacy, AgentChatView(session: s)));
        expect(tester.takeException(), isNull);
        expect(
          Theme.of(tester.element(find.byType(TextField))).brightness,
          brightness,
        );
      });
    }
  });

  testWidgets('a flutter/material.dart app gets the platform\'s theme', (
    tester,
  ) async {
    final s = _session();
    addTearDown(s.close);
    await tester.pumpWidget(_app(_Host.legacy, AgentChatView(session: s)));
    expect(
      Theme.of(tester.element(find.byType(TextField))).platform,
      defaultTargetPlatform,
    );
  }, variant: TargetPlatformVariant.all());

  testWidgets('the selection toolbar takes the theme around the field', (
    tester,
  ) async {
    final theme = ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.green,
        brightness: Brightness.dark,
      ),
    );
    final s = _session();
    addTearDown(s.close);
    await tester.pumpWidget(
      _app(
        _Host.legacy,
        Theme(
          data: theme,
          child: AgentChatView(session: s),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'hello world');
    await tester.pump();
    await tester.longPress(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final toolbarTheme = Theme.of(
      tester.element(find.byType(AdaptiveTextSelectionToolbar)),
    );
    expect(toolbarTheme.colorScheme.primary, theme.colorScheme.primary);
    expect(toolbarTheme.brightness, Brightness.dark);
  });

  group('hosts without Material', () {
    testWidgets('AgentChatView builds in a bare WidgetsApp', (tester) async {
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(
        WidgetsApp(
          color: const Color(0xFF000000),
          pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
            settings: settings,
            pageBuilder: (context, _, _) => builder(context),
          ),
          home: AgentChatView(session: s, hintText: 'ask me'),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('ask me'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'hello');
      expect(tester.takeException(), isNull);
    });

    final bare = <String, Widget Function()>{
      'SkillManagerView': () => SkillManagerView(
        registry: SkillRegistry()
          ..add(_skill('keyed', requireSecret: true), selected: true),
        secretStore: SecretStore(),
        onImport: () async => null,
      ),
      'McpManagerView': () => McpManagerView(
        servers: const [
          McpServerConfig(
            url: 'https://host/mcp',
            name: 'Test Server',
            tools: [McpTool(name: 'echo', description: 'echoes input')],
          ),
        ],
        onChanged: (_) {},
      ),
      'SkillTesterView': () =>
          SkillTesterView(skill: _skill('alpha'), executors: [_FakeExecutor()]),
      'SkillResultView': () => const SkillResultView(
        result: WebviewResult('https://example.com', iframe: false),
      ),
      'AddSkillDisclaimerDialog': () =>
          AddSkillDisclaimerDialog(onConfirm: () {}),
      'SecretEditorDialog': () =>
          SecretEditorDialog(skill: _skill('keyed'), store: SecretStore()),
      'McpToolCallPermissionDialog': () => const McpToolCallPermissionDialog(
        toolName: 'echo',
        argumentJson: '{}',
      ),
    };
    for (final MapEntry(key: name, value: build) in bare.entries) {
      testWidgets('$name builds in a bare WidgetsApp', (tester) async {
        await tester.pumpWidget(
          WidgetsApp(
            color: const Color(0xFF000000),
            pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
              settings: settings,
              pageBuilder: (context, _, _) => builder(context),
            ),
            home: build(),
          ),
        );
        expect(tester.takeException(), isNull);
        if (find.text('Test Server').evaluate().isNotEmpty) {
          await tester.tap(find.text('Test Server'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('echo'), findsOneWidget);
        }
      });
    }

    testWidgets('the chat field\'s toolbar in a bare WidgetsApp', (
      tester,
    ) async {
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(
        WidgetsApp(
          color: const Color(0xFF000000),
          pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
            settings: settings,
            pageBuilder: (context, _, _) => builder(context),
          ),
          home: AgentChatView(session: s),
        ),
      );
      await tester.enterText(find.byType(TextField), 'hello world');
      await tester.pump();
      await tester.longPress(find.byType(TextField));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);
      expect(find.byType(ErrorWidget), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('AgentChatView builds with no Localizations above', (
      tester,
    ) async {
      final s = _session();
      addTearDown(s.close);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(),
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => AgentChatView(session: s, hintText: 'ask me'),
                ),
              ],
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('ask me'), findsOneWidget);
    });
  });
}

void _cases(_Host host) {
  Future<void> pump(WidgetTester tester, Widget body) async {
    await tester.pumpWidget(_app(host, body));
    expect(tester.takeException(), isNull);
  }

  group('SkillResultView renders every variant without throwing', () {
    testWidgets('TextResult', (tester) async {
      await pump(tester, const SkillResultView(result: TextResult('hi')));
      expect(find.text('hi'), findsOneWidget);
    });

    testWidgets('ImageResult', (tester) async {
      await pump(tester, SkillResultView(result: ImageResult(_png)));
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets('WidgetResult renders the native widget verbatim', (
      tester,
    ) async {
      await pump(
        tester,
        const SkillResultView(result: WidgetResult(Text('native widget'))),
      );
      expect(find.text('native widget'), findsOneWidget);
    });

    testWidgets('ErrorResult', (tester) async {
      await pump(tester, const SkillResultView(result: ErrorResult('boom')));
      expect(find.text('boom'), findsOneWidget);
    });

    testWidgets('WebviewResult (non-iframe) shows an open card', (
      tester,
    ) async {
      await pump(
        tester,
        const SkillResultView(
          result: WebviewResult('https://example.com', iframe: false),
        ),
      );
      expect(find.text('Open web page'), findsOneWidget);
    });
  });

  group('SkillManagerView', () {
    testWidgets('lists skills and toggles selection', (tester) async {
      final registry = SkillRegistry()
        ..add(_skill('alpha'), selected: true)
        ..add(_skill('beta'));

      await pump(tester, SkillManagerView(registry: registry));

      expect(find.text('alpha'), findsOneWidget);
      expect(find.text('beta'), findsOneWidget);

      // Toggle 'beta' on via its switch.
      final betaSwitch = find.descendant(
        of: find.ancestor(
          of: find.text('beta'),
          matching: find.byType(ListTile),
        ),
        matching: find.byType(Switch),
      );
      await tester.tap(betaSwitch);
      await tester.pump();
      expect(registry.isSelected('beta'), isTrue);
    });

    testWidgets('empty state when no skills', (tester) async {
      await pump(tester, SkillManagerView(registry: SkillRegistry()));
      expect(find.textContaining('No skills yet'), findsOneWidget);
    });

    testWidgets('removes a skill through its popup menu', (tester) async {
      final registry = SkillRegistry()..add(_skill('alpha'));
      await pump(tester, SkillManagerView(registry: registry));

      await tester.tap(find.byTooltip('Skill actions'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Remove skill'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(registry.all, isEmpty);
    });

    testWidgets('adds a skill from a URL', (tester) async {
      final registry = SkillRegistry();
      await pump(
        tester,
        SkillManagerView(
          registry: registry,
          onAddFromUrl: (url) async => _skill('from-url'),
        ),
      );

      await tester.tap(find.text('From URL'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'https://host/SKILL.md');
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(registry.isSelected('from-url'), isTrue);
      expect(find.text('from-url'), findsOneWidget);
    });

    testWidgets('a failed add inline is shown', (tester) async {
      await pump(
        tester,
        SkillManagerView(
          registry: SkillRegistry(),
          onImport: () async => throw StateError('no file'),
        ),
      );
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      // The disclaimer comes first; agree to it.
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();

      _expectError(tester, host, 'Could not add skill');
    });

    testWidgets('a failed add in the bottom sheet shows a dialog above it', (
      tester,
    ) async {
      _setWindowWidth(tester, 400);
      await pump(tester, const SizedBox(key: _anchor));
      unawaited(
        SkillManagerView.showAdaptive(
          _appContext(tester),
          registry: SkillRegistry(),
          onImport: () async => throw StateError('no file'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('Could not add skill'), findsOneWidget);
    });
  });

  group('McpManagerView', () {
    testWidgets('empty state + add button', (tester) async {
      await pump(tester, McpManagerView(servers: const [], onChanged: (_) {}));
      expect(find.text('Add server'), findsOneWidget);
      expect(find.textContaining('No MCP servers'), findsOneWidget);
    });

    testWidgets('lists a server and its tools', (tester) async {
      const server = McpServerConfig(
        url: 'https://host/mcp',
        name: 'Test Server',
        tools: [McpTool(name: 'echo', description: 'echoes input')],
      );
      await pump(
        tester,
        McpManagerView(servers: const [server], onChanged: (_) {}),
      );
      expect(find.text('Test Server'), findsOneWidget);
      await tester.tap(find.text('Test Server'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('echo'), findsOneWidget);
    });

    testWidgets('a failed connect is shown', (tester) async {
      final reported = <List<McpServerConfig>>[];
      await pump(
        tester,
        McpManagerView(
          servers: const [],
          onChanged: reported.add,
          clientFactory: (config) => _GatedClient(config, Future.value()),
        ),
      );

      await tester.tap(find.text('Add server'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Server URL'),
        'https://host.invalid/mcp',
      );
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();

      _expectError(tester, host, 'could not connect');
      expect(reported.single.single.url, 'https://host.invalid/mcp');
    });

    testWidgets('reports a server added after it closed', (tester) async {
      final reported = <List<McpServerConfig>>[];
      final show = ValueNotifier(true);
      addTearDown(show.dispose);
      final gate = Completer<void>();
      await pump(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: show,
          builder: (context, visible, _) => visible
              ? McpManagerView(
                  servers: const [],
                  onChanged: reported.add,
                  clientFactory: (config) => _GatedClient(config, gate.future),
                )
              : const SizedBox(),
        ),
      );

      await tester.tap(find.text('Add server'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Server URL'),
        'https://host.invalid/mcp',
      );
      await tester.tap(find.text('Add'));
      await tester.pump();

      show.value = false; // the view closes while the server connects
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(reported, hasLength(1));
      expect(reported.single.single.url, 'https://host.invalid/mcp');
    });
  });

  group('SkillTesterView', () {
    testWidgets('constructs and reports no executor', (tester) async {
      await pump(
        tester,
        SkillTesterView(skill: _skill('alpha'), executors: const []),
      );
      expect(find.text('alpha'), findsOneWidget);
      expect(find.text('Run'), findsOneWidget);

      await tester.tap(find.text('Run'));
      await tester.pump();
      expect(find.textContaining('No registered executor'), findsOneWidget);
    });
  });

  group('dialogs construct without throwing', () {
    testWidgets('AddSkillDisclaimerDialog (skill + mcp)', (tester) async {
      await pump(tester, AddSkillDisclaimerDialog(onConfirm: () {}));
      expect(find.text('Add skill'), findsOneWidget);

      await pump(
        tester,
        AddSkillDisclaimerDialog(kind: DisclaimerKind.mcp, onConfirm: () {}),
      );
      expect(find.text('Add MCP server'), findsOneWidget);
    });

    testWidgets('SecretEditorDialog stores into the SecretStore', (
      tester,
    ) async {
      final store = SecretStore();
      await pump(
        tester,
        SecretEditorDialog(
          skill: _skill('keyed', requireSecret: true),
          store: store,
        ),
      );
      expect(find.text('Secret for keyed'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'sk-123');
      await tester.tap(find.text('Done'));
      await tester.pump();
      expect(store.get('keyed'), 'sk-123');
    });

    testWidgets('McpToolCallPermissionDialog shows tool + args', (
      tester,
    ) async {
      await pump(
        tester,
        const McpToolCallPermissionDialog(
          toolName: 'echo',
          argumentJson: '{"text":"hi"}',
          serverName: 'Test Server',
        ),
      );
      expect(find.text('echo'), findsOneWidget);
      expect(find.text('Always allow'), findsOneWidget);
      expect(find.text('Allow once'), findsOneWidget);
      expect(find.text("Don't allow"), findsOneWidget);
    });
  });

  group('static helpers from the app context', () {
    testWidgets('AddSkillDisclaimerDialog.show', (tester) async {
      await pump(tester, const SizedBox(key: _anchor));
      final agreed = AddSkillDisclaimerDialog.show(
        _appContext(tester),
        kind: DisclaimerKind.mcp,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Add MCP server'), findsOneWidget);
      await tester.tap(find.text('I understand'));
      await tester.pumpAndSettle();
      expect(await agreed, isTrue);
    });

    testWidgets('SecretEditorDialog.show', (tester) async {
      final store = SecretStore();
      await pump(tester, const SizedBox(key: _anchor));
      final saved = SecretEditorDialog.show(
        _appContext(tester),
        skill: _skill('keyed', requireSecret: true),
        store: store,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.enterText(find.byType(TextField), 'sk-123');
      await tester.tap(find.byTooltip('Show'));
      await tester.pump();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(await saved, isTrue);
      expect(store.get('keyed'), 'sk-123');
    });

    testWidgets('McpToolCallPermissionDialog.show', (tester) async {
      await pump(tester, const SizedBox(key: _anchor));
      final result = McpToolCallPermissionDialog.show(
        _appContext(tester),
        toolName: 'echo',
        argumentJson: '{"text":"hi"}',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Allow once'));
      await tester.pumpAndSettle();
      expect(await result, McpPermissionResult.allowOnce);
    });

    testWidgets('SkillTesterView.show', (tester) async {
      await pump(tester, const SizedBox(key: _anchor));
      unawaited(
        SkillTesterView.show(
          _appContext(tester),
          skill: _skill('alpha'),
          executors: [_FakeExecutor()],
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(BottomSheet), findsOneWidget);
      await tester.tap(find.text('Run'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('ok'), findsOneWidget);
    });

    for (final (width, wide) in [(400.0, false), (800.0, true)]) {
      final layout = wide ? 'side panel' : 'bottom sheet';

      testWidgets('SkillManagerView.showAdaptive at $width dp: $layout', (
        tester,
      ) async {
        _setWindowWidth(tester, width);
        await pump(tester, const SizedBox(key: _anchor));
        unawaited(
          SkillManagerView.showAdaptive(
            _appContext(tester),
            registry: SkillRegistry()..add(_skill('alpha'), selected: true),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(Dialog), wide ? findsOneWidget : findsNothing);
        expect(find.byType(BottomSheet), wide ? findsNothing : findsOneWidget);
        expect(find.text('Skills'), findsOneWidget);
        expect(find.text('alpha'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.close));
        await tester.pumpAndSettle();
        expect(find.text('alpha'), findsNothing);
      });

      testWidgets('McpManagerView.showAdaptive at $width dp: $layout', (
        tester,
      ) async {
        _setWindowWidth(tester, width);
        await pump(tester, const SizedBox(key: _anchor));
        unawaited(
          McpManagerView.showAdaptive(
            _appContext(tester),
            servers: const [],
            onChanged: (_) {},
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(Dialog), wide ? findsOneWidget : findsNothing);
        expect(find.byType(BottomSheet), wide ? findsNothing : findsOneWidget);
        expect(find.text('MCP servers'), findsOneWidget);
        expect(find.text('Add server'), findsOneWidget);
      });
    }
  });

  group('AgentChatView', () {
    testWidgets('constructs over a session and shows the hint + empty state', (
      tester,
    ) async {
      final s = _session();
      addTearDown(s.close);
      await pump(
        tester,
        AgentChatView(
          session: s,
          hintText: 'ask me',
          emptyState: const Text('nothing yet'),
        ),
      );

      // Empty transcript: the custom empty state shows and the input hint is
      // present, with no exception thrown building the widget tree.
      expect(find.text('nothing yet'), findsOneWidget);
      expect(find.text('ask me'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
    });

    testWidgets('shows the retry and the empty answer after a skill load', (
      tester,
    ) async {
      final s = _session(
        _ScriptedChat([
          [
            const FunctionCallResponse(
              name: 'loadSkill',
              args: {'skillName': 'alpha'},
            ),
          ],
          [], // empty answer → one retry
          [], // still empty → EmptyAnswerEvent
        ]),
      );
      addTearDown(s.close);
      await pump(tester, AgentChatView(session: s));

      await tester.enterText(find.byType(TextField), 'what should I pack?');
      await tester.tap(find.byIcon(Icons.send));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        find.text('No answer after loading "alpha", asking again'),
        findsOneWidget,
      );
      expect(
        find.text('The model gave no answer after loading "alpha"'),
        findsOneWidget,
      );
    });
  });
}
