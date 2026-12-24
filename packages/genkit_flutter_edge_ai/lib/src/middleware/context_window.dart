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
/// Guarantees:
///   * every system message is kept (instructions must survive);
///   * the most-recent message is kept (the current turn's query — trimming it
///     away would make the generation meaningless), even if it alone exceeds
///     the budget — so the kept total can exceed [maxInputTokens];
///   * a kept suffix that would otherwise start on a model/tool turn whose
///     partner was trimmed has that orphaned leading turn dropped, so the
///     retained non-system history normally begins on a `Role.user` turn and a
///     tool-call and its response are never split. The one exception is the
///     always-kept most-recent message: if it is itself a lone non-user turn
///     (e.g. a `tool` response mid tool-loop) it is retained, and a warning is
///     logged.
///
/// When even the pinned messages (all system + the most-recent turn) exceed the
/// budget, the request is forwarded over budget (dropping the query would be
/// worse) and a warning is logged — it does not claim to have fit.
///
/// Token counts are a rough `chars / 4` estimate (plus a flat cost per media
/// part); a tool call or result counts the JSON the model reads, and reasoning
/// nothing, as it is not sent. This undercounts CJK/dense-code text (often ≥ 1 token/char), so leave
/// headroom in [maxInputTokens] rather than treating the budget as exact.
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

  /// Keeps all system messages and the most recent message; drops the oldest
  /// non-system messages until the estimated total fits [budget].
  static List<Message> _trim(List<Message> messages, int budget) {
    if (messages.isEmpty) return messages;

    // Fast path: already fits → return the original list untouched.
    final total = messages.fold<int>(0, (sum, m) => sum + _estimateTokens(m));
    if (total <= budget) return messages;

    final system = <Message>[];
    final rest = <Message>[]; // non-system, original order
    for (final m in messages) {
      (m.role == Role.system ? system : rest).add(m);
    }
    if (rest.isEmpty) return messages; // only system messages — nothing to trim

    final systemCost = system.fold<int>(0, (s, m) => s + _estimateTokens(m));

    // Walk newest→oldest, keeping a contiguous suffix that fits. The most recent
    // message is always kept even if it alone blows the budget.
    final keptReversed = <Message>[];
    var used = systemCost;
    for (var i = rest.length - 1; i >= 0; i--) {
      final cost = _estimateTokens(rest[i]);
      final isMostRecent = i == rest.length - 1;
      if (isMostRecent || used + cost <= budget) {
        keptReversed.add(rest[i]);
        used += cost;
      } else {
        break; // first older message that overflows → drop it and all older
      }
    }

    // Never split a turn pair: the kept suffix can start on a model/tool turn
    // whose partner (the user turn it answered, or the model tool-call it
    // responds to) was just trimmed. Drop such orphaned leading turns so the
    // retained history begins on a user turn — but never drop the most-recent
    // message.
    final chronological = keptReversed.reversed.toList();
    var start = 0;
    while (start < chronological.length - 1 &&
        chronological[start].role != Role.user) {
      start++;
    }
    final kept = chronological.sublist(start);
    final result = [...system, ...kept];

    // Report honestly: the pinned messages (all system + the most-recent turn)
    // can still exceed the budget, in which case the request is forwarded over
    // budget. Never log "fit budget" when it didn't — a misleading success line
    // sends a debugging engineer the wrong way.
    final finalTotal = result.fold<int>(0, (s, m) => s + _estimateTokens(m));
    const logName = 'genkit.flutter_edge_ai.context_window';
    if (finalTotal > budget) {
      developer.log(
        'could not fit budget $budget: pinned system + most-recent messages '
        'total ~$finalTotal tokens; forwarding over budget',
        name: logName,
        level: 900, // WARNING
      );
    } else if (result.length < messages.length) {
      developer.log(
        'trimmed ${messages.length - result.length} of ${messages.length} '
        'messages to fit budget $budget (~$finalTotal tokens)',
        name: logName,
      );
    }

    return result;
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
        chars += jsonEncode({'name': request.name, 'parameters': request.input})
            .length;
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
            response.name.length +
            jsonEncode(response.output).length +
            content.chars;
        mediaParts += content.mediaParts;
      } else if (!part.isReasoning) {
        // Reasoning is left out: models do not read their own back.
        mediaParts++;
      }
    }
    return (chars: chars, mediaParts: mediaParts);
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
