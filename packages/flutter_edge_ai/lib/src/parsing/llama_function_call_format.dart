import 'package:flutter_edge_ai/src/model_response.dart';

import 'function_call_format.dart';
import 'json_function_call_format.dart';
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

    // Llama format: <|python_tag|>[func(...)]<|eot_id|> or just ]. With the
    // tag the Llama rule alone decides, as in [parseAll].
    if (clean.contains(_pythonTag)) {
      return clean.contains('<|eot_id|>') || clean.endsWith(']');
    }
    return _jsonFallback.isFunctionCallComplete(buffer);
  }

  @override
  FunctionCallResponse? parse(String text) {
    if (text.trim().isEmpty) return null;
    // A reply with the tag is the Llama path's alone: a call it refuses is
    // no call, not a reason to read JSON elsewhere in the same text.
    if (text.contains(_pythonTag)) return _parseLlamaCall(text);
    return _jsonFallback.parse(text);
  }

  @override
  List<FunctionCallResponse> parseAll(String text) {
    if (text.trim().isEmpty) return [];
    if (text.contains(_pythonTag)) return _parseAllLlamaCalls(text);
    return _jsonFallback.parseAll(text);
  }

  /// Parse Llama pythonic function calls.
  FunctionCallResponse? _parseLlamaCall(String text) {
    final calls = _parseAllLlamaCalls(text);
    return calls.isNotEmpty ? calls.first : null;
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

    // Match each function call: func_name(args)
    final funcRegex = RegExp(r'(\w+)\(([^)]*)\)');
    for (final match in funcRegex.allMatches(innerContent)) {
      final name = match.group(1)!;
      final argsStr = match.group(2)!;

      final args = _parsePythonArgs(argsStr);
      // All or nothing: a call that does not parse in full runs none of the
      // turn's calls, and the reply stays text.
      if (args == null) return [];
      edgeAiLog(
        'LlamaFormat: Parsed function: $name($args)',
        level: EdgeAiLogLevel.verbose,
      );
      results.add(FunctionCallResponse(name: name, args: args));
    }

    return results;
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
