import 'package:material_ui/material_ui.dart';

/// Gives the agent's widgets what `package:material_ui` needs from above when
/// the host does not provide it, and nothing when it does.
///
/// In a `package:material_ui` app both checks below find the app's own
/// localizations and theme, so the scope returns [child] as is.
/// In an app built on `package:flutter/material.dart` (a separate set of
/// types) it adds:
///
/// * material_ui's English [MaterialLocalizations], through a delegate that
///   accepts every locale (material_ui's own default delegate accepts `en`
///   only, so under a German app the lookup would stay null and crash); the
///   agent's dialogs and sheets get them through [pushAgentDialog] and
///   [pushAgentSheet], the text-selection toolbar through [agentContextMenu];
/// * a material_ui [Theme] that follows the platform brightness (to style the
///   widgets in such an app, wrap them in a material_ui [Theme]).
///
/// The views that hold text fields, tiles or switches bring their own
/// [Material]; the dialogs and sheets have theirs.
class AgentUiScope extends StatelessWidget {
  const AgentUiScope({super.key, required this.child});

  final Widget child;

  static ThemeData? _light;
  static ThemeData? _dark;

  static ThemeData _themeFor(Brightness brightness) => switch (brightness) {
    Brightness.light => _light ??= ThemeData(brightness: Brightness.light),
    Brightness.dark => _dark ??= ThemeData(brightness: Brightness.dark),
  };

  @override
  Widget build(BuildContext context) {
    var result = child;
    if (context.findAncestorWidgetOfExactType<Theme>() == null) {
      final brightness =
          MediaQuery.maybePlatformBrightnessOf(context) ?? Brightness.light;
      result = Theme(data: _themeFor(brightness), child: result);
    }
    if (!_hasMaterialLocalizations(context)) {
      result = _withEnglishMaterialLocalizations(context, result);
    }
    return result;
  }
}

bool _hasMaterialLocalizations(BuildContext context) =>
    Localizations.of<MaterialLocalizations>(context, MaterialLocalizations) !=
    null;

/// Adds the English material_ui localizations to the host's own (which the
/// app's widgets inside the agent's, such as an empty state, still need).
Widget _withEnglishMaterialLocalizations(BuildContext context, Widget child) {
  if (Localizations.maybeLocaleOf(context) == null) {
    // No Localizations at all above (a host without WidgetsApp).
    return Localizations(
      locale: const Locale('en', 'US'),
      delegates: const [
        _EnglishMaterialLocalizationsDelegate(),
        DefaultWidgetsLocalizations.delegate,
      ],
      child: child,
    );
  }
  return Localizations.override(
    context: context,
    delegates: const [_EnglishMaterialLocalizationsDelegate()],
    child: child,
  );
}

/// material_ui's [DefaultMaterialLocalizations] for every locale: the agent's
/// own strings are English, so its Material strings are too.
class _EnglishMaterialLocalizationsDelegate
    extends LocalizationsDelegate<MaterialLocalizations> {
  const _EnglishMaterialLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<MaterialLocalizations> load(Locale locale) =>
      DefaultMaterialLocalizations.load(locale);

  @override
  bool shouldReload(_EnglishMaterialLocalizationsDelegate old) => false;
}

/// The context menu material_ui's [TextField] and [SelectableText] show by
/// default, under [AgentUiScope].
///
/// Flutter builds it in the root [Overlay], capturing the themes from there
/// rather than from the field, so in a `package:flutter/material.dart` app it
/// would find no material_ui localizations.
Widget agentContextMenu(
  BuildContext context,
  EditableTextState editableTextState,
) => AgentUiScope(
  child: AdaptiveTextSelectionToolbar.editableText(
    editableTextState: editableTextState,
  ),
);

/// The material_ui localizations at [context], or the English defaults when
/// the host has none (route labels are read before the page is built).
MaterialLocalizations _localizationsAt(BuildContext context) =>
    Localizations.of<MaterialLocalizations>(context, MaterialLocalizations) ??
    const DefaultMaterialLocalizations();

/// Pushes a material_ui dialog whose page is wrapped in [AgentUiScope].
///
/// Used instead of `showDialog`, which reads material_ui localizations from
/// [context]: the agent's static `show` helpers receive the app's context,
/// which in a `package:flutter/material.dart` app has none.
Future<T?> pushAgentDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  return navigator.push<T>(
    _AgentDialogRoute<T>(
      context: context,
      builder: builder,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierColor:
          DialogTheme.of(context).barrierColor ??
          Theme.of(context).dialogTheme.barrierColor ??
          Colors.black54,
      barrierLabel: _localizationsAt(context).modalBarrierDismissLabel,
    ),
  );
}

/// Pushes a material_ui modal bottom sheet whose page is wrapped in
/// [AgentUiScope]; see [pushAgentDialog]. The sheet's own chrome reads the
/// localizations in the route's context, outside [builder].
Future<T?> pushAgentSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool? showDragHandle,
}) {
  final navigator = Navigator.of(context);
  final localizations = _localizationsAt(context);
  return navigator.push<T>(
    _AgentSheetRoute<T>(
      builder: builder,
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      isScrollControlled: isScrollControlled,
      showDragHandle: showDragHandle,
      barrierLabel: localizations.scrimLabel,
      barrierOnTapHint: localizations.scrimOnTapHint(
        localizations.bottomSheetLabel,
      ),
      modalBarrierColor: Theme.of(context).bottomSheetTheme.modalBarrierColor,
    ),
  );
}

class _AgentDialogRoute<T> extends DialogRoute<T> {
  _AgentDialogRoute({
    required super.context,
    required super.builder,
    super.themes,
    super.barrierColor,
    required String super.barrierLabel,
  }) : super(traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => AgentUiScope(
    child: super.buildPage(context, animation, secondaryAnimation),
  );
}

class _AgentSheetRoute<T> extends ModalBottomSheetRoute<T> {
  _AgentSheetRoute({
    required super.builder,
    super.capturedThemes,
    required super.isScrollControlled,
    super.showDragHandle,
    required String super.barrierLabel,
    super.barrierOnTapHint,
    super.modalBarrierColor,
  });

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => AgentUiScope(
    child: super.buildPage(context, animation, secondaryAnimation),
  );
}
