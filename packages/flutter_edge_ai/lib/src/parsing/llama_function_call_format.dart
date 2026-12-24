import 'package:flutter_edge_ai/src/model_response.dart';

import 'function_call_format.dart';
import 'json_function_call_format.dart';
import 'json_parsing_utils.dart';

import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

/// Llama 3.2 tool call format.
///
/// Format: `<|python_tag|>[func_name(param="value", param2="value2")]`
///
/// Falls back to JSON formats for simpler model outputs.
///
/// Used by: ModelType.llama
class LlamaFunctionCallFormat extends FunctionCallFormat {
  final _jsonFallback = JsonFunctionCallFormat();

  static const _pythonTag = '<|python_tag|>';

  @override
  List<String> get callStartTags => const [_pythonTag];

  @override
  bool isFunctionCallStart(String buffer) {
    final clean = buffer.trim();
    if (clean.isEmpty) return false;

    return clean.contains('<|python_tag|>') ||
        _jsonFallback.isFunctionCallStart(buffer);
  }

  @override
  bool isDefinitelyText(String buffer) {
    final clean = buffer.trim();
    if (clean.length < 5) return false;

    if (isFunctionCallStart(buffer)) return false;

    final early = clean.length > 30 ? clean.substring(0, 30) : clean;
    return !early.contains('{') &&
        !early.toLowerCase().contains('json') &&
        !early.contains('<tool') &&
        !early.contains('<|python');
  }

  @override
  bool isFunctionCallComplete(String buffer) {
    final clean = buffer.trim();
    if (clean.isEmpty) return false;

    // With the tag, a call ends at <|eot_id|> only: a closed `]` or object
    // may still be followed by text that makes the reply no call (all or
    // nothing, [parseAll]). At the end of the stream the buffer is final
    // ([isFunctionCallCompleteAtEnd]).
    if (clean.contains(_pythonTag)) return clean.contains('<|eot_id|>');
    return _jsonFallback.isFunctionCallComplete(buffer);
  }

  /// A tagged call is decided at <|eot_id|> or the end of the stream by the
  /// all-or-nothing parse, as the sync turn reads it, so a long argument does
  /// not turn it into text.
  @override
  bool holdsUntilEnd(String buffer) => buffer.contains(_pythonTag);

  @override
  bool isFunctionCallCompleteAtEnd(String buffer) {
    if (buffer.contains(_pythonTag)) return true;
    return isFunctionCallComplete(buffer);
  }

  @override
  FunctionCallResponse? parse(String text) {
    if (text.trim().isEmpty) return null;
    // With the tag, the same rule as [parseAll]; without it, JSON.
    if (_afterTag(text) == null) return _jsonFallback.parse(text);
    final calls = parseAll(text);
    return calls.isEmpty ? null : calls.first;
  }

  /// With `<|python_tag|>`, the text after the tag (without `<|eot_id|>`)
  /// decides alone: `[func(...)]` is the pythonic list, all or nothing; a
  /// JSON object (Meta's custom-tool form, `{"name": ..., "parameters": ...}`)
  /// is read as JSON, that object only; anything else is no call. A refused
  /// call never lets JSON elsewhere in the reply run instead. Without the
  /// tag, the reply is read as JSON.
  @override
  List<FunctionCallResponse> parseAll(String text) {
    if (text.trim().isEmpty) return [];
    final afterTag = _afterTag(text);
    if (afterTag == null) return _jsonFallback.parseAll(text);
    if (afterTag.startsWith('[')) return _parseAllLlamaCalls(text);
    if (afterTag.startsWith('{')) return _taggedJsonCalls(afterTag) ?? [];
    return [];
  }

  /// The calls after the tag in Meta's JSON form: one or more objects
  /// separated only by whitespace, `;` or `,`, every one a call
  /// (`{"name": ..., "parameters": ...}`). All or nothing, as the pythonic
  /// list: null when an object is no call, one is not closed, or other text
  /// is left over.
  static List<FunctionCallResponse>? _taggedJsonCalls(String content) {
    final calls = <FunctionCallResponse>[];
    var i = 0;
    while (true) {
      i = _skipSeparators(content, i);
      if (i == content.length) break;
      if (content[i] != '{') return null;
      final end = _objectEnd(content, i);
      if (end < 0) return null;
      final call = JsonParsingUtils.parseJsonString(content.substring(i, end));
      if (call == null) return null;
      calls.add(call);
      i = end;
    }
    return calls.isEmpty ? null : calls;
  }

  static int _skipSeparators(String text, int from) {
    var i = from;
    while (i < text.length && ' \t\r\n;,'.contains(text[i])) {
      i++;
    }
    return i;
  }

  /// The index just past the object that opens at [start], or -1 when it is
  /// not closed; braces inside strings do not count.
  static int _objectEnd(String text, int start) {
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < text.length; i++) {
      final c = text[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == r'\') {
          escaped = true;
        } else if (c == '"') {
          inString = false;
        }
        continue;
      }
      if (c == '"') {
        inString = true;
      } else if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0) return i + 1;
      }
    }
    return -1;
  }

  /// The text after the first `<|python_tag|>`, without `<|eot_id|>` and
  /// trimmed; null when [text] has no tag.
  static String? _afterTag(String text) {
    final index = text.indexOf(_pythonTag);
    if (index < 0) return null;
    return text
        .substring(index + _pythonTag.length)
        .replaceAll('<|eot_id|>', '')
        .trim();
  }

  /// Parse all Llama pythonic function calls.
  /// Format: [func_name(param="value", param2="value2")]
  List<FunctionCallResponse> _parseAllLlamaCalls(String text) {
    // Extract content after <|python_tag|>
    final tagIndex = text.indexOf('<|python_tag|>');
    if (tagIndex < 0) return [];

    var content = text.substring(tagIndex + '<|python_tag|>'.length);
    // Remove trailing <|eot_id|>
    content = content.replaceAll('<|eot_id|>', '').trim();

    // Match [func1(...), func2(...)]
    final listMatch = RegExp(r'^\[([\s\S]*)\]$').firstMatch(content);
    if (listMatch == null) return [];

    final innerContent = listMatch.group(1)!;
    final results = <FunctionCallResponse>[];

    // All or nothing: a call that does not parse in full, or other text
    // between the calls, runs none of them, and the reply stays text.
    var i = 0;
    while (true) {
      i = _skipSeparators(innerContent, i);
      if (i == innerContent.length) break;
      final open = _callOpen.matchAsPrefix(innerContent, i);
      if (open == null) return [];
      final close = _callClose(innerContent, open.end);
      if (close < 0) return [];

      final name = open.group(1)!;
      final args = _parsePythonArgs(innerContent.substring(open.end, close));
      if (args == null) return [];
      i = close + 1;
      edgeAiLog(
        'LlamaFormat: Parsed function: $name($args)',
        level: EdgeAiLogLevel.verbose,
      );
      results.add(FunctionCallResponse(name: name, args: args));
    }

    return results;
  }

  static final _callOpen = RegExp(r'(\w+)\(');

  /// An argument with a closed quoted value: `key="value"`, `key='value'`.
  static final _quotedArg = RegExp(
    r"""\s*\w+\s*=\s*(?:"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')""",
  );

  /// The index of the `)` that closes the call whose arguments start at
  /// [start], or -1 when there is none. A `)` inside a [_quotedArg] does not
  /// count. As in [_parsePythonArgs], a quote opens a value only right after
  /// an argument's own `=`, not later inside an unquoted value.
  static int _callClose(String text, int start) {
    var i = start;
    var atArgument = true;
    while (i < text.length) {
      final quoted = atArgument ? _quotedArg.matchAsPrefix(text, i) : null;
      if (quoted != null) {
        i = quoted.end;
        continue;
      }
      if (text[i] == ')') return i;
      atArgument = text[i] == ',';
      i++;
    }
    return -1;
  }

  /// Parse Python-style keyword arguments: param="value", param2='value2'.
  /// Null when the arguments are not that in full: a value that opens a quote
  /// and does not close it (`q="`), or text no argument covers (an
  /// apostrophe that closes a single-quoted value early, `q='don't'`, leaves
  /// `t'`). Inside a quoted value `\'`, `\"` and `\\` are unescaped.
  Map<String, dynamic>? _parsePythonArgs(String argsStr) {
    final args = <String, dynamic>{};
    if (argsStr.trim().isEmpty) return args;

    // Match key=value pairs, handling quoted strings: double- and
    // single-quoted (Python's two), so a comma inside either stays in it.
    final argRegex = RegExp(
      r'''(\w+)\s*=\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^,]+)''',
    );
    var covered = 0;
    for (final match in argRegex.allMatches(argsStr)) {
      // Between and around the arguments only separators.
      if (!_onlySeparators(argsStr.substring(covered, match.start))) {
        return null;
      }
      covered = match.end;
      final key = match.group(1)!;
      var value = match.group(2)!.trim();

      // Remove surrounding quotes. A value that opens a quote must close it
      // with the same one; a lone quote opens and closes nothing.
      if (value.startsWith('"') || value.startsWith("'")) {
        if (value.length < 2 || !value.endsWith(value[0])) return null;
        value = value
            .substring(1, value.length - 1)
            .replaceAllMapped(_escape, (m) => m.group(1)!);
      }

      // Try to parse as number
      final intVal = int.tryParse(value);
      if (intVal != null) {
        args[key] = intVal;
        continue;
      }
      final doubleVal = double.tryParse(value);
      if (doubleVal != null) {
        args[key] = doubleVal;
        continue;
      }
      // Boolean
      if (value == 'True' || value == 'true') {
        args[key] = true;
        continue;
      }
      if (value == 'False' || value == 'false') {
        args[key] = false;
        continue;
      }

      args[key] = value;
    }
    if (!_onlySeparators(argsStr.substring(covered))) return null;

    return args;
  }

  static final _escape = RegExp(r'''\\(['"\\])''');

  static bool _onlySeparators(String text) =>
      text.trim().replaceAll(',', '').trim().isEmpty;
}
