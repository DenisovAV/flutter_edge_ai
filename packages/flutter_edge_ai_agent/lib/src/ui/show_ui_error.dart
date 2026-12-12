import 'package:material_ui/material_ui.dart';

import 'agent_ui_scope.dart';

/// Shows [message] as a snack bar in the nearest [ScaffoldMessenger], or in a
/// dialog when there is none or when [context] is inside a popup route (a
/// bottom sheet or dialog), whose page would hide the snack bar.
///
/// These widgets are built on `package:material_ui`. In a material_ui app the
/// error goes to the app's messenger. An app built on
/// `package:flutter/material.dart` has only that library's messenger, a
/// different type these widgets cannot reach, so there the error goes to a
/// dialog. Either way it is shown, never dropped.
void showUiError(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger != null && ModalRoute.of(context) is! PopupRoute) {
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
