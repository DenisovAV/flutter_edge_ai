import 'package:flutter/foundation.dart'
    show SynchronousFuture, defaultTargetPlatform;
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

  // ThemeData takes the platform when it is built; one per platform and
  // brightness, so a cached theme never answers for another platform.
  static final _themes = <(TargetPlatform, Brightness), ThemeData>{};

  static ThemeData _themeFor(Brightness brightness) {
    final platform = defaultTargetPlatform;
    return _themes[(platform, brightness)] ??= ThemeData(
      brightness: brightness,
      platform: platform,
    );
  }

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
///
/// The host's resources are handed over as already loaded, not loaded again: a
/// [Localizations] loads every delegate it is given, and an app delegate that
/// loads asynchronously would leave the agent's widgets blank until it has.
/// The host's text direction is kept: [Localizations] sets the one of its
/// locale, which an app may have overridden.
Widget _withEnglishMaterialLocalizations(BuildContext context, Widget child) {
  final locale = Localizations.maybeLocaleOf(context);
  final host = context.findAncestorWidgetOfExactType<Localizations>();
  final direction = Directionality.maybeOf(context);
  return Localizations(
    locale: locale ?? const Locale('en', 'US'),
    delegates: [
      const _EnglishMaterialLocalizationsDelegate(),
      if (host == null)
        // No Localizations at all above (a host without WidgetsApp).
        DefaultWidgetsLocalizations.delegate
      else
        for (final delegate in host.delegates)
          if (Localizations.of<Object>(context, delegate.type)
              case final loaded?)
            // Localizations requires a delegate typed for WidgetsLocalizations.
            if (loaded is WidgetsLocalizations)
              _LoadedDelegate<WidgetsLocalizations>(delegate, locale, loaded)
            else
              _LoadedDelegate<Object>(delegate, locale, loaded),
    ],
    child: direction == null
        ? child
        : Directionality(textDirection: direction, child: child),
  );
}

/// A host delegate with the resource it has already loaded for [_locale].
///
/// Any other locale, which a `Localizations.override` below the agent's
/// widgets may ask for, is loaded by the host's delegate itself.
class _LoadedDelegate<T extends Object> extends LocalizationsDelegate<T> {
  const _LoadedDelegate(this._delegate, this._locale, this._resource);

  final LocalizationsDelegate<dynamic> _delegate;
  final Locale? _locale;
  final T _resource;

  @override
  Type get type => _delegate.type;

  @override
  bool isSupported(Locale locale) =>
      locale == _locale || _delegate.isSupported(locale);

  @override
  Future<T> load(Locale locale) => locale == _locale
      ? SynchronousFuture<T>(_resource)
      : _delegate.load(locale).then((resource) => resource as T);

  @override
  bool shouldReload(_LoadedDelegate<T> old) =>
      !identical(old._resource, _resource) ||
      !identical(old._delegate, _delegate) ||
      old._locale != _locale;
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

/// The context menu of the agent's [TextField]s and [SelectableText]s.
///
/// Where the field supports it (iOS 16 and later), the system's own edit menu,
/// as material_ui's default builder does. Otherwise material_ui's adaptive
/// toolbar under the field's themes and [AgentUiScope]: Flutter builds the
/// menu in the root [Overlay], capturing the themes from there rather than
/// from the field, so it would miss a material_ui [Theme] around the agent's
/// widgets and, in a `package:flutter/material.dart` app, find no material_ui
/// localizations. Every button gets its label from material_ui's
/// [MaterialLocalizations]: on iOS and macOS the toolbar would otherwise read
/// cupertino_ui's localizations, which such an app does not have either.
Widget agentContextMenu(
  BuildContext context,
  EditableTextState editableTextState,
) {
  if (SystemContextMenu.isSupportedByField(editableTextState)) {
    // The menu's item titles come from WidgetsLocalizations, which a host
    // without a WidgetsApp does not have.
    return AgentUiScope(
      child: SystemContextMenu.editableText(
        editableTextState: editableTextState,
      ),
    );
  }
  // The themes around the field (a material_ui Theme the app wraps the
  // agent's widgets in, or the scope's), which the root Overlay does not have.
  final fieldThemes = InheritedTheme.capture(
    from: editableTextState.context,
    to: null,
  );
  return fieldThemes.wrap(
    AgentUiScope(
      child: Builder(
        builder: (context) {
          final localizations = MaterialLocalizations.of(context);
          return AdaptiveTextSelectionToolbar.buttonItems(
            anchors: editableTextState.contextMenuAnchors,
            buttonItems: [
              for (final item in editableTextState.contextMenuButtonItems)
                item.label != null
                    ? item
                    : item.copyWith(
                        label: _buttonLabel(item.type, localizations),
                      ),
            ],
          );
        },
      ),
    ),
  );
}

String _buttonLabel(
  ContextMenuButtonType type,
  MaterialLocalizations localizations,
) => switch (type) {
  ContextMenuButtonType.cut => localizations.cutButtonLabel,
  ContextMenuButtonType.copy => localizations.copyButtonLabel,
  ContextMenuButtonType.paste => localizations.pasteButtonLabel,
  ContextMenuButtonType.selectAll => localizations.selectAllButtonLabel,
  ContextMenuButtonType.delete => localizations.deleteButtonTooltip,
  ContextMenuButtonType.lookUp => localizations.lookUpButtonLabel,
  ContextMenuButtonType.searchWeb => localizations.searchWebButtonLabel,
  ContextMenuButtonType.share => localizations.shareButtonLabel,
  ContextMenuButtonType.liveTextInput => localizations.scanTextButtonLabel,
  ContextMenuButtonType.custom => '',
};

/// The material_ui localizations at [context], or the English defaults when
/// the host has none (route labels are read before the page is built).
MaterialLocalizations _localizationsAt(BuildContext context) =>
    Localizations.of<MaterialLocalizations>(context, MaterialLocalizations) ??
    const DefaultMaterialLocalizations();

/// The barrier colour material_ui's own `showDialog` and
/// `showModalBottomSheet` use when no theme sets one (from material_ui 1.12):
/// the scheme's scrim at 32% in Material 3, [Colors.black54] in Material 2.
Color _defaultBarrierColor(BuildContext context) {
  final theme = Theme.of(context);
  return theme.useMaterial3
      // material_ui's own value: scrim.withOpacity(0.32), alpha 82 of 255.
      ? theme.colorScheme.scrim.withAlpha((255 * 0.32).round())
      : Colors.black54;
}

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
          _defaultBarrierColor(context),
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
      modalBarrierColor:
          Theme.of(context).bottomSheetTheme.modalBarrierColor ??
          _defaultBarrierColor(context),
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
