import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:material_ui/material_ui.dart';

/// Shows an image in a model's text as its alt text. The default builder loads
/// it, so a model could make the app send a request to any address.
Widget buildImageAsAltText(MarkdownImageConfig config) =>
    Text(config.alt ?? '');
