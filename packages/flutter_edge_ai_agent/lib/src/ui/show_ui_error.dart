import 'package:material_ui/material_ui.dart';

import 'agent_ui_scope.dart';

/// Shows [message] as a snack bar when [context] is under a material_ui
/// [Scaffold] on a page that is not a popup route, otherwise in a dialog: with
/// no Scaffold of its own page the snack bar would fail (no Scaffold to show
/// it), or show on a page underneath; a bottom sheet or dialog would hide it.
///
/// These widgets are built on `package:material_ui`. Under a material_ui Scaffold the
/// error goes to the app's messenger. An app built on
/// `package:flutter/material.dart` has only that library's messenger, a
/// different type these widgets cannot reach, so there the error goes to a
/// dialog. Either way it is shown, never dropped.
void showUiError(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger != null &&
      Scaffold.maybeOf(context) != null &&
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
