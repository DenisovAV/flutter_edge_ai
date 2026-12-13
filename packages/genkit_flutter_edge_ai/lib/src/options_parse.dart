import 'package:schemantic/schemantic.dart';
import 'package:genkit/plugin.dart';

/// 0.12 option keys that moved to the app's loader or to Genkit's own
/// request fields, with where they went: a 0.12 config fails loudly instead
/// of being ignored.
const Map<String, String> kMovedOptions = {
  'maxTokens': 'the model loader: getActiveModel(maxTokens:)',
  'supportImage': 'the model loader: getActiveModel(supportImage:)',
  'supportAudio': 'the model loader: getActiveModel(supportAudio:)',
  'enableSpeculativeDecoding':
      'the model loader: getActiveModel(enableSpeculativeDecoding:)',
  'preferredBackend': 'the loader: getActive…(preferredBackend:)',
  'preferredVisionBackend':
      'the model loader: getActiveModel(preferredVisionBackend:)',
  'preferredAudioBackend':
      'the model loader: getActiveModel(preferredAudioBackend:)',
  'toolChoice': "Genkit's own toolChoice: ai.generate(toolChoice: …)",
  'systemInstruction': "Genkit's system: ai.generate(system: …)",
};

/// Reads a request's options of [schema], or throws INVALID_ARGUMENT: for a
/// key the schema does not list (a 0.12 key names where it moved, see
/// [kMovedOptions]), a value of the wrong type or one outside its bounds.
/// The generated getters cast lazily, so unvalidated a string where a number
/// belongs would fail later as a `TypeError`.
Future<T?> parseOptions<T>(
  Map<String, dynamic>? json,
  SchemanticType<T> schema,
  T Function(Map<String, dynamic>) fromJson, {
  required String what,
}) async {
  if (json == null) return null;
  final known =
      (schema.jsonSchema()['properties'] as Map?)?.keys.toSet() ??
      const <Object?>{};
  for (final key in json.keys) {
    if (known.contains(key)) continue;
    final moved = kMovedOptions[key];
    throw GenkitException(
      moved == null
          ? 'Invalid $what: unknown option "$key".'
          : 'Invalid $what: "$key" is no request option since '
                'genkit_flutter_edge_ai 0.13.0; it moved to $moved.',
      status: StatusCode.invalidArgument,
    );
  }
  final errors = await schema.validate(json);
  if (errors.isNotEmpty) {
    throw GenkitException(
      'Invalid $what: ${errors.map((e) => e.toErrorString()).join('; ')}',
      status: StatusCode.invalidArgument,
    );
  }
  return fromJson(json);
}
