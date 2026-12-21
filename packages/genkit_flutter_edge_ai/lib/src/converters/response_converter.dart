import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';

/// The `ref` of the [index]th tool call of a turn when the engine gave the call
/// no [gemma.FunctionCallResponse.id], counted from 0 in the order the model
/// emitted them. Genkit matches each tool response to its request by `ref`,
/// falling back to the tool's name, so without one two calls to the same tool
/// in one turn collide.
String toolCallRef(int index) => 'call_$index';

/// The `ref` of each of a turn's [calls], in order: the call's own id, unless
/// an earlier call of the turn already has that ref, else the first
/// [toolCallRef] from its index on that no earlier call uses. Refs never
/// repeat within a turn, which Genkit needs to pair each response with its
/// request. Only earlier calls count, so the refs of a streamed chunk,
/// computed with the calls before it, are the ones the final response gives
/// them.
List<String> toolCallRefs(List<gemma.FunctionCallResponse> calls) {
  final used = <String>{};
  final refs = <String>[];
  for (final (index, call) in calls.indexed) {
    var ref = call.id;
    if (ref == null || used.contains(ref)) {
      var n = index;
      while (used.contains(toolCallRef(n))) {
        n++;
      }
      ref = toolCallRef(n);
    }
    used.add(ref);
    refs.add(ref);
  }
  return refs;
}

/// Converts a completed flutter_edge_ai response into a Genkit [ModelResponse].
///
/// Maps:
/// - Text → [ModelResponse] with [TextPart]
/// - Function call → [ModelResponse] with [ToolRequestPart], its `ref` the
///   call's id, or a numbered ref when it has none ([toolCallRefs])
/// - Reasoning → prepended [ReasoningPart] before text/tool content
/// - Narration (what the model wrote before its calls,
///   `gemma.Message.narration`) → a [TextPart] each, before the
///   [ToolRequestPart]s
ModelResponse convertFinalResponse(
  String fullText, {
  List<gemma.FunctionCallResponse>? functionCalls,
  List<String> narrations = const [],
  String? reasoningText,
  double? latencyMs,
  FinishReason finishReason = FinishReason.stop,
}) {
  final content = <Part>[];

  if (reasoningText != null && reasoningText.isNotEmpty) {
    content.add(ReasoningPart(reasoning: reasoningText));
  }

  if (functionCalls != null && functionCalls.isNotEmpty) {
    for (final narration in narrations) {
      content.add(TextPart(text: narration));
    }
    final refs = toolCallRefs(functionCalls);
    for (final (index, call) in functionCalls.indexed) {
      content.add(
        ToolRequestPart(
          toolRequest: ToolRequest(
            ref: refs[index],
            name: call.name,
            input: call.args,
          ),
        ),
      );
    }
  } else if (fullText.isNotEmpty) {
    content.add(TextPart(text: fullText));
  }

  return ModelResponse(
    finishReason: finishReason,
    message: Message(role: Role.model, content: content),
    latencyMs: latencyMs,
  );
}

/// Converts a streaming [gemma.ModelResponse] chunk to a Genkit [ModelResponseChunk].
///
/// Used with `context.sendChunk()` for streaming model output. Tool calls get
/// their refs from [toolCallRefs] over [earlierCalls], the calls the turn
/// already streamed, and this chunk's, so a chunk's refs match the final
/// response's.
ModelResponseChunk convertStreamChunk(
  gemma.ModelResponse chunk, {
  List<gemma.FunctionCallResponse> earlierCalls = const [],
}) {
  List<Part> requests(List<gemma.FunctionCallResponse> calls) {
    final refs = toolCallRefs([...earlierCalls, ...calls])
        .skip(earlierCalls.length)
        .toList();
    return [
      for (final (i, c) in calls.indexed)
        ToolRequestPart(
          toolRequest: ToolRequest(ref: refs[i], name: c.name, input: c.args),
        ),
    ];
  }

  final List<Part> content = switch (chunk) {
    gemma.TextResponse(:final token) => [TextPart(text: token)],
    final gemma.FunctionCallResponse single => requests([single]),
    gemma.ParallelFunctionCallResponse(:final calls) => requests(calls),
    gemma.ThinkingResponse(:final content) => [
      if (content.isNotEmpty) ReasoningPart(reasoning: content),
    ],
  };

  return ModelResponseChunk(role: Role.model, content: content);
}

/// Genkit's finish reason for how core says a turn ended
/// (`InferenceChat.lastTurnEnd`); null, when the engine cannot say exactly,
/// is [FinishReason.unknown].
FinishReason finishReasonOf(gemma.TurnEnd? end) => switch (end) {
  gemma.TurnEnd.endOfSequence => FinishReason.stop,
  gemma.TurnEnd.outputLimit ||
  gemma.TurnEnd.contextLimit => FinishReason.length,
  gemma.TurnEnd.stopped || gemma.TurnEnd.closed => FinishReason.aborted,
  null => FinishReason.unknown,
};

/// Genkit usage for one generation: the engine's token counts where it
/// reports them, the media the request carried, and the time to first token
/// and decode speed under `custom`. Null when there is nothing to report.
///
/// [turn] is the turn's own numbers (`InferenceChat.lastTurnMetrics`); when
/// the engine reports none, [metrics], its session's, are used instead.
/// A zero is treated as "not reported": an engine that cannot count tokens
/// returns 0 rather than null.
GenerationUsage? convertUsage(
  gemma.SessionMetrics? metrics, {
  gemma.TurnMetrics? turn,
  int inputImages = 0,
  int inputAudioFiles = 0,
}) {
  int? positive(int? value) => (value != null && value > 0) ? value : null;
  final int? inputTokens;
  final int? outputTokens;
  final int? totalTokens;
  final double? timeToFirstTokenMs;
  final double? tokensPerSecond;
  if (turn != null) {
    inputTokens = positive(turn.inputTokens);
    outputTokens = positive(turn.outputTokens);
    totalTokens = inputTokens != null && outputTokens != null
        ? inputTokens + outputTokens
        : null;
    timeToFirstTokenMs = switch (turn.timeToFirstToken) {
      final time? => time.inMicroseconds / 1000,
      null => null,
    };
    tokensPerSecond = turn.tokensPerSecond;
  } else {
    inputTokens = positive(metrics?.inputTokens);
    outputTokens = positive(metrics?.outputTokens);
    totalTokens = positive(metrics?.totalTokens);
    timeToFirstTokenMs = metrics?.timeToFirstTokenMs;
    tokensPerSecond = metrics?.tokensPerSecond;
  }
  final custom = <String, dynamic>{
    'timeToFirstTokenMs': ?timeToFirstTokenMs,
    'tokensPerSecond': ?tokensPerSecond,
  };
  final usage = GenerationUsage(
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    totalTokens: totalTokens,
    inputImages: positive(inputImages),
    inputAudioFiles: positive(inputAudioFiles),
    custom: custom.isEmpty ? null : custom,
  );
  return usage.toJson().isEmpty ? null : usage;
}
