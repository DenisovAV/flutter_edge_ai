import 'package:material_ui/material_ui.dart';

import 'agent_ui_scope.dart';

/// Shows [message] as a snack bar when [context] is under a material_ui
/// [Scaffold], outside its drawers, whose messenger is the nearest one, on a
/// page that is not a popup route; otherwise in a dialog. With no Scaffold of
/// its own page, or a messenger below the Scaffold, the snack bar would fail
/// (no Scaffold to show it) or show on a page underneath; a drawer, bottom
/// sheet or dialog would hide it. The drawer check finds a material_ui
/// [Drawer] (a `NavigationDrawer` builds one); a custom widget used as
/// `Scaffold.drawer` or `endDrawer` still gets the snack bar, which shows once
/// the drawer closes.
///
/// These widgets are built on `package:material_ui`. Under a material_ui Scaffold the
/// error goes to the app's messenger. An app built on
/// `package:flutter/material.dart` has only that library's messenger, a
/// different type these widgets cannot reach, so there the error goes to a
/// dialog. Either way it is shown, never dropped.
void showUiError(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final scaffold = Scaffold.maybeOf(context);
  if (messenger != null &&
      scaffold != null &&
      // The messenger that shows snack bars on this Scaffold, not one below it.
      identical(ScaffoldMessenger.maybeOf(scaffold.context), messenger) &&
      // A snack bar stays under an open drawer.
      context.findAncestorWidgetOfExactType<Drawer>() == null &&
      ModalRoute.of(context) is! PopupRoute) {
    messenger.showSnackBar(SnackBar(content: Text(message)));
    return;
  }
  pushAgentDialog<void>(
    context,
    builder: (context) => AlertDialog(
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}
