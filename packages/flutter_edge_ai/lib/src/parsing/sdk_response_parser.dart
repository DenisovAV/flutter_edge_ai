import 'dart:convert';

import 'package:flutter_edge_ai/src/model_response.dart';
import 'package:flutter_edge_ai/src/tool.dart';

import 'escaped_call_syntax.dart';
import 'function_gemma_format.dart';
import 'function_gemma_wire.dart';

/// Parser for LiteRT-LM SDK Chat Completions JSON responses.
///
/// Used by [InferenceChat] when the active session backend exposes
/// `lastRawResponse` (FFI/LiteRT-LM path with structured `tool_calls`).
/// The SDK already converts native `<|tool_call>...<tool_call|>` Gemma 4
/// tokens into OpenAI-style JSON via `chat_template.jinja` + minja, so this
/// helper just walks the JSON and surfaces [FunctionCallResponse]s.
///
/// Parsing rules mirror upstream Python `Conversation._handle_tool_calls`
/// (`python/litert_lm/conversation.py`).
class SdkResponseParser {
  /// Extract all function calls from an SDK response JSON string.
  ///
  /// Accepts the structural variants observed in the wild:
  /// 1. Top-level `tool_calls` list (Gemma 4 standard path).
  /// 2. `content` array entries with `type: "tool_call"` (multimodal).
  /// 3. Concatenated multi-document JSON — when the model emits two or more
  ///    `<|tool_call>...<tool_call|>` blocks, the SDK serializes them as
  ///    separate `{role:assistant,tool_calls:[...]}{role:assistant,tool_calls:[...]}`
  ///    documents back-to-back rather than wrapping them in an array. We split
  ///    on top-level `}{` boundaries and parse each fragment.
  ///
  /// Each call element may be either OpenAI-style
  /// (`{type: "function", function: {name, arguments}}`) or flat
  /// (`{name, arguments}`) — both accepted.
  ///
  /// String values inside `arguments` (and nested maps/lists) are stripped of
  /// the `<|"|>` Gemma 4 escape token, which leaks through SDK parsing.
  static List<FunctionCallResponse> extractToolCalls(String jsonStr) {
    final result = <FunctionCallResponse>[];
    for (final fragment in _splitConcatenatedJson(jsonStr)) {
      final Map<String, dynamic> json;
      try {
        final parsed = jsonDecode(fragment);
        if (parsed is! Map<String, dynamic>) continue;
        json = parsed;
      } on FormatException {
        continue;
      }
      _harvestCalls(json, result);
    }
    // Raw Gemma 4 `<|tool_call>call:NAME{...}<tool_call|>` tokens, when the
    // structured pass found nothing. `@litert-lm/core` 0.12.1 and 0.14.0 left
    // every web call as text (verified with Gemma 4 E4B); from 0.18.0 the web
    // runtime, like native, converts a complete call itself, so this reads a
    // block the runtime did not convert (cut off or malformed) and history
    // text that carries the tokens.
    if (result.isEmpty && jsonStr.contains(_rawToolCallOpen)) {
      result.addAll(_rawTokenCalls(_responseText(jsonStr)));
    }
    // FunctionGemma, same reason: when its call comes back as text rather than
    // `tool_calls` — the web SDK, or a `.litertlm` exported without the
    // function_gemma model type, whose runtime creates no tool-call channel —
    // parse the wire format the model wrote.
    if (result.isEmpty && jsonStr.contains(functionGemmaStartCall)) {
      result.addAll(FunctionGemmaCallFormat().parseAll(_responseText(jsonStr)));
    }
    return result;
  }

  /// The text a raw response carries: the `content` string or text items of
  /// every concatenated fragment, or [jsonStr] itself when no fragment is a
  /// response. A fragment with neither `content` nor `role` is not one: the
  /// `{}` of a FunctionGemma call with no arguments is valid JSON too. A
  /// response without `content` (a thought alone) carries no text.
  static String _responseText(String jsonStr) {
    final text = StringBuffer();
    var parsedAny = false;
    for (final fragment in _splitConcatenatedJson(jsonStr)) {
      final Object? parsed;
      try {
        parsed = jsonDecode(fragment);
      } on FormatException {
        continue;
      }
      if (parsed is! Map<String, dynamic>) continue;
      if (!parsed.containsKey('content') && !parsed.containsKey('role')) {
        continue;
      }
      parsedAny = true;
      final content = parsed['content'];
      if (content is String) text.write(content);
      if (content is List) {
        for (final item in content) {
          if (item is Map && item['type'] == 'text' && item['text'] is String) {
            text.write(item['text']);
          }
        }
      }
    }
    return parsedAny ? text.toString() : jsonStr;
  }

  static const _rawToolCallOpen = '<|tool_call>';
  static const _gemma4Escape = '<|"|>';

  /// Parse the raw Gemma 4 tool-call tokens the web SDK leaves untouched:
  /// `<|tool_call>call:NAME{key:value,...}<tool_call|>`, written by Gemma 4's
  /// `format_argument` — strings between `<|"|>`, numbers, booleans and null
  /// bare, objects and lists nested (see `escaped_call_syntax.dart`). The
  /// closing `<tool_call|>` may be cut off by the stop token.
  ///
  /// [text] is the decoded response text, so a string value carries its quotes
  /// and newlines, not their JSON escapes. All or nothing: a call that does not
  /// parse in full returns no calls, and the chat then surfaces the raw text
  /// instead of running the other calls of that turn.
  static List<FunctionCallResponse> _rawTokenCalls(String text) {
    final calls = <FunctionCallResponse>[];
    var from = text.indexOf(_rawToolCallOpen);
    while (from != -1) {
      final call = findEscapedCall(
        text,
        start: _rawToolCallOpen,
        escape: _gemma4Escape,
        from: from,
      );
      if (call == null) return const [];
      final args = parseEscapedCallArguments(call.body, escape: _gemma4Escape);
      if (args == null) return const [];
      calls.add(FunctionCallResponse(name: call.name, args: args));
      from = text.indexOf(_rawToolCallOpen, call.end);
    }
    return calls;
  }

  /// Split a string that may be one JSON object or a concatenation of multiple
  /// top-level objects (e.g. `{...}{...}`). Tracks brace depth while ignoring
  /// braces inside string literals so it doesn't false-cut on `"a{b}"`.
  static Iterable<String> _splitConcatenatedJson(String input) sync* {
    int depth = 0;
    int start = -1;
    bool inString = false;
    bool escape = false;
    for (var i = 0; i < input.length; i++) {
      final c = input[i];
      if (escape) {
        escape = false;
        continue;
      }
      if (c == r'\') {
        escape = true;
        continue;
      }
      if (c == '"') {
        inString = !inString;
        continue;
      }
      if (inString) continue;
      if (c == '{') {
        if (depth == 0) start = i;
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0 && start >= 0) {
          yield input.substring(start, i + 1);
          start = -1;
        }
      }
    }
  }

  static void _harvestCalls(
    Map<String, dynamic> json,
    List<FunctionCallResponse> out,
  ) {
    void addFromCallObject(Object? raw) {
      if (raw is! Map<String, dynamic>) return;
      Map<String, dynamic>? fn;
      if (raw['type'] == 'function' &&
          raw['function'] is Map<String, dynamic>) {
        fn = raw['function'] as Map<String, dynamic>;
      } else if (raw['name'] is String) {
        fn = raw;
      }
      if (fn == null) return;
      final name = fn['name'];
      if (name is! String) return;
      final rawArgs = fn['arguments'];
      final args = rawArgs is Map<String, dynamic>
          ? _stripEscapeTokens(rawArgs) as Map<String, dynamic>
          : <String, dynamic>{};
      // The call's id, OpenAI-style on the call object or flat beside the
      // name, read as toolCallsOf reads it.
      final id = raw['id'] ?? fn['id'];
      out.add(
        FunctionCallResponse(
          name: name,
          args: args,
          id: id is String && id.isNotEmpty ? id : null,
        ),
      );
    }

    final topLevel = json['tool_calls'];
    if (topLevel is List) {
      for (final call in topLevel) {
        addFromCallObject(call);
      }
    }

    // `content` is a List for the multimodal tool_call shape, but a plain
    // String on the web path (a stringified Message) — guard the cast so the
    // raw-token fallback downstream still gets a chance to run.
    final content = json['content'];
    if (content is List<dynamic>) {
      for (final item in content) {
        if (item is Map<String, dynamic> && item['type'] == 'tool_call') {
          addFromCallObject(item['tool_call']);
        }
      }
    }
  }

  /// Recursively strip Gemma 4 `<|"|>` escape tokens from string values.
  ///
  /// Workaround for an SDK quirk observed on macOS GPU 2026-04-29 where
  /// minja-rendered escape tokens leak into the parsed `arguments` map (e.g.
  /// `"<|\"|>red<|\"|>"` instead of `"red"`). Walks Maps and Lists so nested
  /// argument values are also cleaned.
  static dynamic _stripEscapeTokens(dynamic value) {
    if (value is String) return value.replaceAll(_gemma4Escape, '');
    if (value is Map) {
      return value.map((k, v) => MapEntry(k as String, _stripEscapeTokens(v)));
    }
    if (value is List) return value.map(_stripEscapeTokens).toList();
    return value;
  }

  /// Clean a raw SDK response JSON string by recursively stripping
  /// `<|"|>` escape tokens. Used by `chat.dart` before writing the
  /// assistant turn into chat history — without this the next request
  /// echoes the escape tokens back to the model and Gemma 4 starts
  /// reproducing them in subsequent `tool_calls` arguments (#248).
  ///
  /// Returns the cleaned JSON string, or the input unchanged if it isn't
  /// valid JSON (the caller falls back to writing the raw string in that
  /// case).
  static String cleanRawForHistory(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      return jsonEncode(_stripEscapeTokens(decoded));
    } on FormatException {
      return rawJson;
    }
  }

  /// Serialize [tools] into the OpenAI Chat Completions JSON format that
  /// LiteRT-LM SDK expects in `litert_lm_conversation_config_set_tools`.
  /// SDK then applies `chat_template.jinja` (via minja) to render native
  /// Gemma 4 `<|tool>declaration:...<tool|>` tokens.
  ///
  /// Reference: upstream `c/engine_test.cc::CreateConversationConfigWithTools`.
  static String serializeToolsForSdk(List<Tool> tools) => jsonEncode([
    for (final tool in tools)
      {
        'type': 'function',
        'function': {
          'name': tool.name,
          'description': tool.description,
          'parameters': tool.parameters,
        },
      },
  ]);

  /// Build the role-`tool` message that returns a turn's tool results to the
  /// model. One message carries every result, so a model that made parallel
  /// calls reads all of their answers before it continues. The item shape
  /// mirrors upstream Python `Conversation._handle_tool_calls`
  /// (`{"type": "tool_response", "name", "response"}`), which the Gemma 4 and
  /// FunctionGemma data processors format natively — as
  /// `<|tool_response>response:NAME{...}<tool_response|>` and
  /// `<start_function_response>response:NAME{...}<end_function_response>`.
  ///
  /// It has to be role `tool`. Sent as a user message, the template opens a new
  /// user turn and then a new model turn, and FunctionGemma answers that by
  /// calling the same function again instead of reading the result.
  static String buildToolResponsesJson(
    List<({String name, Object? response})> responses,
  ) => jsonEncode({
    'role': 'tool',
    'content': [
      for (final r in responses)
        {'type': 'tool_response', 'name': r.name, 'response': r.response},
    ],
  });

  /// The `response` object for a tool result carried in `Message.text`, which
  /// `Message.toolResponse` fills with the JSON-encoded map. The runtime formats
  /// an object as `NAME{key:value,...}`; anything else — a hand-built message
  /// holding plain text — goes under `value`, the key FunctionGemma's template
  /// uses for a scalar response.
  static Map<String, Object?> toolResponsePayload(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      return {'value': decoded};
    } on FormatException {
      return {'value': text};
    }
  }
}

/// The text `InferenceChat` records for a turn's tool calls: the raw
/// response's call objects, each cleaned as by
/// [SdkResponseParser.cleanRawForHistory], without the text written before
/// them, which is the message's narration ([toolCallNarrationOf]).
///
/// - `tool_calls` objects: role and calls only, without the text chunks
///   streamed before them and without any text a call chunk carries itself.
///   A Gemma 4 turn can be a sentence and then a call; its raw response is
///   then one JSON object per streamed chunk. An empty `tool_calls` list is no
///   call.
/// - calls inside a `content` list (`{"type":"tool_call"}` parts): role and
///   those parts only.
/// - raw call tokens in the text (`<|tool_call>`, FunctionGemma's
///   `<start_function_call>`), when there is prose before them: the text from
///   the first call token, as one `{"role":"assistant","content":…}` object
///   (or as text, when the response was not JSON).
///
/// Anything else is kept as [SdkResponseParser.cleanRawForHistory] returns it.
///
/// Internal to core: `engine.dart` exports only [SdkResponseParser].
String toolCallsRawForHistory(String raw) {
  final calls = StringBuffer();
  for (final fragment in SdkResponseParser._splitConcatenatedJson(raw)) {
    final Object? parsed;
    try {
      parsed = jsonDecode(fragment);
    } on FormatException {
      continue;
    }
    if (parsed is! Map) continue;
    final role = parsed['role'];
    if (parsed case {'tool_calls': final List toolCalls}
        when toolCalls.isNotEmpty) {
      // Role and calls only: a chunk can carry text or reasoning next to its
      // calls, and neither is the call.
      final callOnly = <String, Object?>{
        if (parsed.containsKey('role')) 'role': role,
        'tool_calls': toolCalls,
      };
      calls.write(jsonEncode(SdkResponseParser._stripEscapeTokens(callOnly)));
      continue;
    }
    if (parsed['content'] case final List content) {
      final callParts = [
        for (final part in content)
          if (part is Map && part['type'] == 'tool_call') part,
      ];
      if (callParts.isNotEmpty) {
        final callOnly = <String, Object?>{
          if (parsed.containsKey('role')) 'role': role,
          'content': callParts,
        };
        calls.write(jsonEncode(SdkResponseParser._stripEscapeTokens(callOnly)));
      }
    }
  }
  if (calls.isNotEmpty) return calls.toString();
  final text = SdkResponseParser._responseText(raw);
  final at = _firstRawCallToken(text);
  if (at > 0) {
    final call = text.substring(at);
    return text == raw
        ? call
        : jsonEncode({'role': 'assistant', 'content': call});
  }
  return SdkResponseParser.cleanRawForHistory(raw);
}

/// Where the first raw call token stands in [text]: Gemma 4's `<|tool_call>`
/// or FunctionGemma's `<start_function_call>`; -1 when there is none.
int _firstRawCallToken(String text) {
  final starts = [
    text.indexOf(SdkResponseParser._rawToolCallOpen),
    text.indexOf(functionGemmaStartCall),
  ].where((i) => i >= 0);
  return starts.isEmpty ? -1 : starts.reduce((a, b) => a < b ? a : b);
}

/// What the model wrote in a raw response before its calls, for
/// `Message.narration`: the text parts of each chunk's `content` (a string
/// or a list of parts), in order, up to the last call — a `tool_calls`
/// object (after the chunk's own content) or a `tool_call` part of a
/// `content` list; reasoning on a channel left out. With no structured call,
/// the response text before its first raw call token (`<|tool_call>`,
/// `<start_function_call>`). Empty when there is no call or no text before
/// it. Untrimmed: the chat cleans it.
///
/// Internal to core: `engine.dart` exports only [SdkResponseParser].
String toolCallNarrationOf(String raw) {
  final pieces = <({String text, bool call})>[];
  for (final fragment in SdkResponseParser._splitConcatenatedJson(raw)) {
    final Object? parsed;
    try {
      parsed = jsonDecode(fragment);
    } on FormatException {
      continue;
    }
    if (parsed is! Map) continue;
    switch (parsed['content']) {
      case final String content:
        pieces.add((text: content, call: false));
      case final List<Object?> parts:
        for (final part in parts) {
          if (part case {'type': 'text', 'text': final String t}) {
            pieces.add((text: t, call: false));
          } else if (part case {'type': 'tool_call'}) {
            pieces.add((text: '', call: true));
          }
        }
    }
    final calls = parsed['tool_calls'];
    if (calls is List && calls.isNotEmpty) pieces.add((text: '', call: true));
  }
  final last = pieces.lastIndexWhere((p) => p.call);
  if (last >= 0) return [for (final p in pieces.take(last)) p.text].join();
  final text = SdkResponseParser._responseText(raw);
  final at = _firstRawCallToken(text);
  return at < 0 ? '' : text.substring(0, at);
}

/// The JSON documents of [input], one object or several back to back
/// (`{...}{...}`), as [SdkResponseParser] splits a raw response.
///
/// Internal to core: `engine.dart` exports only [SdkResponseParser].
Iterable<String> splitSdkJsonDocuments(String input) =>
    SdkResponseParser._splitConcatenatedJson(input);
