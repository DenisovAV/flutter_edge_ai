import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

import 'package:flutter_edge_ai/src/model_response.dart';

import 'function_call_format.dart';
import 'json_function_call_format.dart';

// DeepSeek special tokens (full-width Unicode characters)
const _toolCallsBegin = '<｜tool▁calls▁begin｜>';
const _toolCallBegin = '<｜tool▁call▁begin｜>';
const _toolSep = '<｜tool▁sep｜>';
const _toolCallEnd = '<｜tool▁call▁end｜>';

/// DeepSeek V3 tool call format.
///
/// Format:
/// ```
/// <｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function
/// <｜tool▁sep｜>get_weather
/// {"location": "NYC"}
/// <｜tool▁call▁end｜><｜tool▁calls▁end｜>
/// ```
/// The arguments are plain JSON, or JSON in a Markdown code fence, as the chat
/// templates of DeepSeek R1 and V3 write them.
///
/// Falls back to JSON formats for simpler model outputs, not for a reply that
/// names its function after `<｜tool▁sep｜>`: there the JSON is arguments.
///
/// Used by: ModelType.deepSeek
class DeepSeekFunctionCallFormat extends FunctionCallFormat {
  final _jsonFallback = JsonFunctionCallFormat();

  @override
  List<String> get callStartTags => const [_toolCallsBegin, _toolCallBegin];

  @override
  bool isFunctionCallStart(String buffer) {
    final clean = buffer.trim();
    if (clean.isEmpty) return false;

    return clean.contains(_toolCallsBegin) ||
        clean.contains(_toolCallBegin) ||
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
        !early.contains('<｜tool');
  }

  @override
  bool isFunctionCallComplete(String buffer) {
    final clean = buffer.trim();
    if (clean.isEmpty) return false;

    if (clean.contains(_toolCallBegin) && clean.contains(_toolCallEnd)) {
      return true;
    }
    // The end of a code fence ends the arguments, not the call.
    if (_namesFunction(clean)) return clean.contains(_toolCallEnd);
    return _jsonFallback.isFunctionCallComplete(buffer);
  }

  /// Text flushed out of an open call would leave its arguments to be read as
  /// a call of their own.
  @override
  bool holdsUntilEnd(String buffer) => buffer.contains(_toolCallBegin);

  @override
  FunctionCallResponse? parse(String text) {
    if (text.trim().isEmpty) return null;

    final deepSeekResult = _parseDeepSeekCall(text);
    if (deepSeekResult != null) return deepSeekResult;
    if (_namesFunction(text)) return null;

    return _jsonFallback.parse(text);
  }

  @override
  List<FunctionCallResponse> parseAll(String text) {
    if (text.trim().isEmpty) return [];

    final results = _parseAllDeepSeekCalls(text);
    if (results.isNotEmpty) return results;
    if (_namesFunction(text)) return [];

    return _jsonFallback.parseAll(text);
  }

  /// Whether a separator names a function before its argument object.
  /// An opening brace after the nearest individual or group begin tag makes
  /// the separator part of the JSON. Without a tag, check from the reply start.
  static bool _namesFunction(String text) {
    for (final separator in _namedCall.allMatches(text)) {
      final begin = max(
        text.lastIndexOf(_toolCallBegin, separator.start),
        text.lastIndexOf(_toolCallsBegin, separator.start),
      );
      final brace = text.lastIndexOf('{', separator.start);
      if (brace <= begin) return true;
    }
    return false;
  }

  static final _namedCall = RegExp(
    '${RegExp.escape(_toolSep)}\\s*(?!\\{|```)\\S',
  );

  static final _codeFence = RegExp(r'^```(?:json)?([\s\S]*)```$');

  /// The arguments in [json], the object after [functionName]. The chat's tools
  /// prompt asks for `{"name": ..., "parameters": ...}`, so a model may repeat
  /// the whole call there: then its parameters are the arguments.
  static Map<String, dynamic> _argsOf(
    String functionName,
    Map<String, dynamic> json,
  ) => switch (json) {
    {'name': final name, 'parameters': final Map<String, dynamic> parameters}
        when name == functionName && json.length == 2 =>
      parameters,
    _ => json,
  };

  /// Parse a single DeepSeek tool call.
  FunctionCallResponse? _parseDeepSeekCall(String text) {
    final calls = _parseAllDeepSeekCalls(text);
    return calls.isNotEmpty ? calls.first : null;
  }

  /// Parse all DeepSeek tool calls from text.
  List<FunctionCallResponse> _parseAllDeepSeekCalls(String text) {
    final results = <FunctionCallResponse>[];

    // Match each tool call block
    final callRegex = RegExp(
      '${RegExp.escape(_toolCallBegin)}[\\s\\S]*?${RegExp.escape(_toolSep)}(\\S+)\\s*([\\s\\S]*?)${RegExp.escape(_toolCallEnd)}',
    );

    for (final match in callRegex.allMatches(text)) {
      final functionName = match.group(1)!.trim();
      final rawArgs = match.group(2)!.trim();
      final argsStr = _codeFence.firstMatch(rawArgs)?.group(1) ?? rawArgs;

      try {
        final json = jsonDecode(argsStr);
        if (json is Map<String, dynamic>) {
          final args = _argsOf(functionName, json);
          edgeAiLog(
            'DeepSeekFormat: Parsed function: $functionName($args)',
            level: EdgeAiLogLevel.verbose,
          );
          results.add(FunctionCallResponse(name: functionName, args: args));
        }
      } catch (e) {
        edgeAiLog('DeepSeekFormat: Failed to parse args for $functionName: $e');
      }
    }

    return results;
  }
}
