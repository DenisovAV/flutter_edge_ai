import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:genkit/plugin.dart';

/// Registry name of the context-window trimmer. Shared by the plugin's
/// [GenkitPlugin.middleware] registration and the [trimContext] ref so the two
/// can never drift apart.
const kContextWindowMiddlewareName = 'flutter-edge-ai-context-window';

/// The text Genkit writes into the prompt for an output [schema]: its
/// `jsonSchemaInstructions`, which the constrained-output simulation uses. It
/// is not exported, so it is rebuilt here; a test pins the two together.
String schemaInstructionsText(Map<String, dynamic> schema) =>
    'Output should be in JSON format and conform to the following '
    'schema:\n\n```\n${const JsonEncoder.withIndent('  ').convert(schema)}\n```\n';

/// Flat per-media-part token estimate (images/audio don't have a text length to
/// measure; this keeps a long multimodal turn from being counted as ~free).
const _kMediaPartTokenEstimate = 256;

/// Middleware that trims the oldest conversation turns so a request fits the
/// on-device model's context window (KV-cache budget).
///
/// On-device Gemma runs with a fixed, small context window (`maxTokens`, 1024
/// for most `.litertlm` models). A long multi-turn chat silently overflows it
/// and the native runtime fails to allocate the KV cache mid-generation (see
/// the `maxTokens = CONTEXT window` note in the repo's AGENTS.md). This
/// middleware drops the oldest **non-system** messages before the model call.
///
/// Keeps every system message, the latest user message and the newest round
/// of that turn (a model message and the tool messages that follow it).
/// Older rounds of the current turn are kept whole, newest first, until one
/// exceeds the budget. Earlier turns are considered only when the full
/// current turn fits. They are kept from newest to oldest, dropping any
/// leading model or tool messages whose user message was trimmed. With no
/// user message, an over-budget request keeps its most recent non-system
/// message.
///
/// When the required messages exceed [maxInputTokens], the middleware
/// forwards them over budget and prints a warning.
///
/// Token counts are a rough `chars / 4` estimate plus a flat cost per media
/// part. The estimate includes tool calls and results and excludes reasoning,
/// which is omitted from the prompt. CJK and dense code can use more tokens
/// per character, so leave headroom in [maxInputTokens].
class ContextWindowMiddleware extends GenerateMiddleware {
  /// [maxInputTokens] must be greater than 0 ([ArgumentError] otherwise).
  ContextWindowMiddleware({required this.maxInputTokens}) {
    // Fail loud on a nonsensical budget rather than silently mis-trimming:
    // a non-positive one would keep only the last turn.
    if (maxInputTokens <= 0) {
      throw ArgumentError.value(
        maxInputTokens,
        'maxInputTokens',
        'must be greater than 0',
      );
    }
  }

  /// The input-token budget: the model's context window minus the room the
  /// reply needs. For `flutter-edge-ai/model` that window is the loader's
  /// `getActiveModel(maxTokens:)`; with 4096 and up to 512 reply tokens,
  /// pass 3584. The request's config is not read: neither Genkit Dart nor
  /// this plugin's request options carry the window.
  final int maxInputTokens;

  @override
  Future<ModelResponse> model(
    ModelRequest request,
    ActionFnArg<ModelResponseChunk, ModelRequest, void> ctx,
    Future<ModelResponse> Function(
      ModelRequest request,
      ActionFnArg<ModelResponseChunk, ModelRequest, void> ctx,
    )
    next,
  ) {
    // A constrained request still carrying its schema gets the schema written
    // into the prompt downstream (by the model, or a later
    // simulateConstrainedGeneration), after this trims: hold room for it.
    final output = request.output;
    final schema = output?.schema;
    final schemaTokens = output?.constrained == true && schema != null
        ? (schemaInstructionsText(schema).length / 4).ceil()
        : 0;
    final budget = maxInputTokens - schemaTokens;
    if (budget <= 0) {
      // The output schema takes the whole budget. Surfacing this beats
      // silently deleting the whole history down to the last turn.
      throw GenkitException(
        'Context-window trimmer: input budget is <= 0 (maxInputTokens '
        '$maxInputTokens, output schema ~$schemaTokens tokens). Raise '
        'maxInputTokens.',
        status: StatusCode.invalidArgument,
      );
    }

    request.messages = _trim(request.messages, budget);
    return next(request, ctx);
  }

  static List<Message> _trim(List<Message> messages, int budget) {
    final system = <Message>[];
    final rest = <({Message message, int tokens})>[];
    var total = 0;
    var systemCost = 0;
    for (final message in messages) {
      final tokens = _estimateTokens(message);
      total += tokens;
      if (message.role == Role.system) {
        system.add(message);
        systemCost += tokens;
      } else {
        rest.add((message: message, tokens: tokens));
      }
    }
    if (total <= budget) return messages;
    if (rest.isEmpty) {
      _warnOverBudget(total, budget);
      return messages;
    }

    final lastUser = rest.lastIndexWhere(
      (entry) => entry.message.role == Role.user,
    );
    final pinned = lastUser < 0 ? rest.length - 1 : lastUser;
    var used = systemCost + rest[pinned].tokens;

    // Walk the current turn backwards, consuming each model message with its
    // trailing tool messages. The newest round is required even over budget.
    var firstRound = rest.length;
    while (firstRound > pinned + 1) {
      var start = firstRound - 1;
      var cost = rest[start].tokens;
      while (start > pinned + 1 && rest[start].message.role == Role.tool) {
        start--;
        cost += rest[start].tokens;
      }
      if (firstRound < rest.length && used + cost > budget) break;
      firstRound = start;
      used += cost;
    }

    // Restore the original older-turn rule once the current turn fits.
    // Count messages backwards, but keep only a suffix starting at a user.
    var firstKept = pinned;
    if (lastUser >= 0 && firstRound == lastUser + 1) {
      var candidate = used;
      for (var i = lastUser - 1; i >= 0; i--) {
        candidate += rest[i].tokens;
        if (candidate > budget) break;
        if (rest[i].message.role == Role.user) {
          firstKept = i;
          used = candidate;
        }
      }
    }

    final result = [
      ...system,
      for (var i = firstKept; i <= pinned; i++) rest[i].message,
      for (var i = firstRound; i < rest.length; i++) rest[i].message,
    ];
    if (used > budget) {
      _warnOverBudget(used, budget);
    } else if (result.length < messages.length) {
      developer.log(
        'trimmed ${messages.length - result.length} of ${messages.length} '
        'messages to fit budget $budget (~$used tokens)',
        name: 'genkit.flutter_edge_ai.context_window',
      );
    }
    return result;
  }

  static void _warnOverBudget(int tokens, int budget) {
    // ignore: avoid_print
    print(
      '[genkit_flutter_edge_ai] WARNING: required context is about '
      '$tokens tokens for a budget of $budget; forwarding over budget.',
    );
  }

  /// Rough token estimate: total characters / 4, plus a flat cost per media
  /// part.
  static int _estimateTokens(Message message) {
    final (:chars, :mediaParts) = _measure(message.content);
    return (chars / 4).ceil() + mediaParts * _kMediaPartTokenEstimate;
  }

  /// The characters the model reads for [parts], and the parts that have no
  /// text to measure.
  ///
  /// Uses [PartExtension.isText] / [PartExtension.text] and the like rather
  /// than an `is TextPart` check: `Message.content` reconstructs every element
  /// as a base [Part] (via `Part.fromJson`), so a subtype test never matches
  /// and would miscount every text part as media.
  static ({int chars, int mediaParts}) _measure(Iterable<Part> parts) {
    var chars = 0;
    var mediaParts = 0;
    for (final part in parts) {
      if (part.isText) {
        chars += (part.text ?? '').length;
      } else if (part.isToolRequest) {
        final request = part.toolRequest!;
        chars += _jsonLength({
          'name': request.name,
          'parameters': request.input,
        });
      } else if (part.isToolResponse) {
        final response = part.toolResponse!;
        final content = _measure([
          for (final item in response.content ?? const <dynamic>[])
            if (item is Part)
              item
            else if (item is Map)
              Part.fromJson(Map<String, dynamic>.from(item)),
        ]);
        chars +=
            response.name.length + _jsonLength(response.output) + content.chars;
        mediaParts += content.mediaParts;
      } else if (!part.isReasoning) {
        // Reasoning is left out: models do not read their own back.
        mediaParts++;
      }
    }
    return (chars: chars, mediaParts: mediaParts);
  }

  static int _jsonLength(Object? value) {
    try {
      return jsonEncode(value).length;
    } on JsonUnsupportedObjectError {
      // Estimation runs on history that may be trimmed. The converter still
      // validates the actual payload of every retained tool call and result.
      return value.toString().length;
    }
  }
}

/// [config]'s [key] as an integer, or null when it is not set. The
/// constructor judges its range.
int? _intMiddlewareConfig(Map<String, dynamic>? config, String key) {
  final value = config?[key];
  if (value == null) return null;
  if (value is num && value.isFinite && value == value.roundToDouble()) {
    return value.toInt();
  }
  throw ArgumentError.value(value, key, 'must be an integer');
}

/// The middleware definition to register from the plugin's
/// [GenkitPlugin.middleware] hook.
///
/// The config is a plain `Map<String, dynamic>` (`{maxInputTokens}`) rather
/// than a schemantic type. Genkit serializes a
/// middleware ref's config through `_configToMap` (which calls `toJson()`)
/// before it reaches the factory on the reflection/Dev-UI path; a Map survives
/// that verbatim, whereas a plain value class with no `toJson()` would be
/// nulled out and drop every [trimContext] argument. A Map keeps the config
/// intact on **both** the in-process and serialized paths with no code
/// generation.
GenerateMiddlewareDef<Map<String, dynamic>> contextWindowMiddlewareDef() {
  return generateMiddleware<Map<String, dynamic>>(
    name: kContextWindowMiddlewareName,
    create: (config, ctx) => ContextWindowMiddleware(
      maxInputTokens:
          _intMiddlewareConfig(config, 'maxInputTokens') ??
          (throw ArgumentError.notNull('maxInputTokens')),
    ),
  );
}

/// Reference the context-window trimmer in a generate call:
///
/// ```dart
/// await ai.generate(
///   model: flutterEdgeAi.model(),
///   prompt: '…',
///   use: [trimContext(maxInputTokens: 800)],
/// );
/// ```
///
/// [maxInputTokens] is the budget: the model's context window minus the room
/// the reply needs (`getActiveModel(maxTokens: 4096)` with up to 512 reply
/// tokens → 3584). An output schema the request asks for is held back from
/// it as well, since it is written into the prompt after the trimmer runs.
GenerateMiddlewareRef<Map<String, dynamic>> trimContext({
  required int maxInputTokens,
}) {
  return middlewareRef<Map<String, dynamic>>(
    name: kContextWindowMiddlewareName,
    config: {'maxInputTokens': maxInputTokens},
  );
}
