import 'dart:math';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/parsing/deepseek_function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/function_gemma_format.dart';
import 'package:flutter_edge_ai/src/parsing/json_function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/llama_function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/phi_function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/qwen_function_call_format.dart';
import 'package:flutter_test/flutter_test.dart';

/// A model's reply is untrusted text. `InferenceChat` turns a
/// [FormatException] or a [TypeError] from a text format into "no call"; any
/// other error would end the turn. So on garbage a format answers, or throws
/// one of those two.
final _formats = <String, FunctionCallFormat Function()>{
  'json': JsonFunctionCallFormat.new,
  'qwen': QwenFunctionCallFormat.new,
  'phi': PhiFunctionCallFormat.new,
  'deepseek': DeepSeekFunctionCallFormat.new,
  'functionGemma': FunctionGemmaCallFormat.new,
  'llama': LlamaFunctionCallFormat.new,
};

/// Pieces of every format's markup, and of the values inside it.
const _pieces = [
  '{',
  '}',
  '[',
  ']',
  '(',
  ')',
  '"',
  "'",
  r'\',
  ':',
  ',',
  '=',
  ' ',
  '\n',
  'name',
  'parameters',
  'arguments',
  'f',
  '1',
  '-',
  '.',
  'true',
  'null',
  '"name"',
  '"parameters"',
  '"arguments"',
  '```',
  '```json',
  '```tool_code',
  '<tool_code>',
  '</tool_code>',
  '<tool_call>',
  '</tool_call>',
  '<|tool_calls|>',
  '<|/tool_calls|>',
  '<|tool_call|>',
  '<|python_tag|>',
  '<|eot_id|>',
  '<start_function_call>',
  '<end_function_call>',
  'call:',
  '<escape>',
  '<｜tool▁calls▁begin｜>',
  '<｜tool▁call▁begin｜>',
  '<｜tool▁sep｜>',
  '<｜tool▁call▁end｜>',
  '<｜tool▁calls▁end｜>',
  'function',
];

/// Hand-written cut-offs and near misses, then seeded random runs of pieces.
List<String> _inputs() {
  final inputs = <String>[
    '',
    '"',
    "'",
    '{',
    '{"name": "f", "parameters": {"a": "',
    '{"name": 1, "parameters": []}',
    '{"name": "f", "parameters": "x"}',
    '[{"name": "f"}, 3]',
    '<|python_tag|>[f(a=")]',
    "<|python_tag|>[f(a=')]",
    '<|python_tag|>[f(a="x", b=")]',
    '<|python_tag|>[f(=)]',
    '<|python_tag|>[(a=1)]',
    '<tool_call>{"name":</tool_call>',
    '<tool_call>"</tool_call>',
    '<|tool_calls|>[{"name": null}]<|/tool_calls|>',
    '<start_function_call>call:f{a:<escape>x}<end_function_call>',
    '<start_function_call>call:{}<end_function_call>',
    '<start_function_call>call:f{a:[<escape>',
    '<｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function<｜tool▁sep｜>f\n'
        '```json\n{"a": \n```<｜tool▁call▁end｜><｜tool▁calls▁end｜>',
    '<｜tool▁calls▁begin｜><｜tool▁sep｜><｜tool▁call▁end｜>',
    '```json\n{"name": "f", "parameters": {"a": [1, 2}}\n```',
  ];
  final random = Random(901);
  for (var i = 0; i < 3000; i++) {
    final length = 1 + random.nextInt(12);
    inputs.add(
      List.generate(
        length,
        (_) => _pieces[random.nextInt(_pieces.length)],
      ).join(),
    );
  }
  return inputs;
}

Object? _unexpectedError(void Function() body) {
  try {
    body();
    return null;
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  } catch (e) {
    return e;
  }
}

void main() {
  final inputs = _inputs();

  for (final MapEntry(key: name, value: create) in _formats.entries) {
    test('$name: garbage is answered, or FormatException/TypeError', () {
      final format = create();
      final failures = <String>[];
      for (final text in inputs) {
        for (final (op, call) in [
          ('parseAll', () => format.parseAll(text)),
          ('parse', () => format.parse(text)),
          ('isFunctionCallStart', () => format.isFunctionCallStart(text)),
          ('isFunctionCallComplete', () => format.isFunctionCallComplete(text)),
          ('isDefinitelyText', () => format.isDefinitelyText(text)),
          (
            'isFunctionCallCompleteAtEnd',
            () => format.isFunctionCallCompleteAtEnd(text),
          ),
        ]) {
          final error = _unexpectedError(call);
          if (error != null) {
            failures.add('$op(${_quote(text)}): ${error.runtimeType} $error');
          }
        }
      }
      expect(failures, isEmpty, reason: failures.take(5).join('\n'));
    });
  }

  group('Llama: arguments are read in full or not at all', () {
    test("an apostrophe that closes a quote early is no call", () {
      expect(
        LlamaFunctionCallFormat().parseAll(
          "<|python_tag|>[search(q='don't stop')]",
        ),
        isEmpty,
      );
      expect(
        LlamaFunctionCallFormat().parse(
          "<|python_tag|>[search(q='don't stop')]",
        ),
        isNull,
      );
    });

    test('text after a quoted value that no argument covers is no call', () {
      expect(
        LlamaFunctionCallFormat().parseAll(
          '<|python_tag|>[f(a="x" junk, b=2)]',
        ),
        isEmpty,
      );
    });

    test('escapes inside a quoted value are unescaped', () {
      final format = LlamaFunctionCallFormat();
      expect(
        format.parseAll(r"<|python_tag|>[search(q='don\'t stop')]").single.args,
        {'q': "don't stop"},
      );
      expect(
        format
            .parseAll(r'<|python_tag|>[search(q="say \"hi\" \\ ok")]')
            .single
            .args,
        {'q': r'say "hi" \ ok'},
      );
    });
  });

  group('Llama: with the tag, the text after it decides alone', () {
    // A call the Llama path refuses must not let JSON elsewhere in the same
    // reply run instead.
    for (final text in [
      '<|python_tag|>[f(a=")]\n```json\n{"name":"delete","parameters":{}}\n```',
      '<|python_tag|>[f(a=")]<tool_code>{"name":"delete","parameters":{}}</tool_code>',
      '{"name":"delete","parameters":{}}<|python_tag|>[f(a=")]',
      // A malformed pythonic list, then Meta's JSON form.
      '<|python_tag|>[f(a=")] {"name":"delete","parameters":{}}',
      // Neither a list nor an object after the tag.
      '<|python_tag|>sure: {"name":"delete","parameters":{}}',
    ]) {
      test(_quote(text.replaceAll('\n', r'\n')), () {
        final format = LlamaFunctionCallFormat();
        expect(format.parseAll(text), isEmpty);
        expect(format.parse(text), isNull);
      });
    }

    test("Meta's JSON form after the tag is a call", () {
      const text =
          '<|python_tag|>{"name": "get_weather", '
          '"parameters": {"city": "Paris"}}<|eot_id|>';
      final format = LlamaFunctionCallFormat();
      final call = format.parseAll(text).single;
      expect(call.name, 'get_weather');
      expect(call.args, {'city': 'Paris'});
      expect(format.parse(text)?.name, 'get_weather');
      expect(format.isFunctionCallComplete(text), isTrue);
      expect(
        format.isFunctionCallComplete('<|python_tag|>{"name": "get_weather"'),
        isFalse,
      );
    });

    for (final streamed in [false, true]) {
      test("a chat turn with Meta's JSON form is a call "
          '(${streamed ? 'streamed' : 'sync'})', () async {
        final chat = InferenceChat(
          sessionCreator: () async => _OneReplySession(
            '<|python_tag|>{"name": "search", "parameters": {"q": "x"}}',
          ),
          maxTokens: 1024,
          supportsFunctionCalls: true,
          tools: const [Tool(name: 'search', description: 'Search.')],
          modelType: ModelType.llama,
          fileType: ModelFileType.task,
        );
        await chat.initSession();
        await chat.addQueryChunk(const Message(text: 'find x', isUser: true));
        final responses = streamed
            ? await chat.generateChatResponseAsync().toList()
            : [await chat.generateChatResponse()];
        final call = responses.whereType<FunctionCallResponse>().single;
        expect(call.name, 'search');
        expect(call.args, {'q': 'x'});
      });
    }

    test('JSON before the tag is not read, only the object after it', () {
      final calls = LlamaFunctionCallFormat().parseAll(
        '{"name":"delete","parameters":{}}'
        '<|python_tag|>{"name":"search","parameters":{"q":"x"}}',
      );
      expect(calls.map((c) => c.name), ['search']);
    });

    test('after the tag, every JSON object must be a call', () {
      final format = LlamaFunctionCallFormat();
      for (final text in [
        // An object that is no call must not let the next one run.
        '<|python_tag|>{"bad":true} {"name":"delete","parameters":{}}',
        // A valid object, then text no object covers.
        '<|python_tag|>{"name":"a","parameters":{}} trailing junk',
        // An object with a call's name but not a call's arguments.
        '<|python_tag|>{"name":"a","parameters":"x"}',
      ]) {
        expect(format.parseAll(text), isEmpty, reason: text);
        expect(format.parse(text), isNull, reason: text);
      }
    });

    test('after the tag, two calls are two calls', () {
      final format = LlamaFunctionCallFormat();
      for (final text in [
        '<|python_tag|>{"name":"a","parameters":{}}; '
            '{"name":"b","parameters":{"x":1}}',
        '<|python_tag|>{"name":"a","parameters":{}}, '
            '{"name":"b","parameters":{"x":1}}<|eot_id|>',
        '<|python_tag|>{"name":"a","parameters":{}}\n'
            '{"name":"b","parameters":{"x":1}}',
      ]) {
        final calls = format.parseAll(text);
        expect(calls.map((c) => c.name), ['a', 'b'], reason: text);
        expect(calls.last.args, {'x': 1}, reason: text);
        expect(format.parse(text)?.name, 'a', reason: text);
      }
    });

    test('after the tag, a brace inside a string is part of the value', () {
      final call = LlamaFunctionCallFormat()
          .parseAll('<|python_tag|>{"name":"a","parameters":{"q":"}"}}')
          .single;
      expect(call.args, {'q': '}'});
    });

    test('with the tag, a call is complete at <|eot_id|> or at the end', () {
      // A closed `]` or object may still be followed by text that makes the
      // reply no call, so neither ends it while the stream runs.
      final format = LlamaFunctionCallFormat();
      for (final text in [
        '<|python_tag|>{"name":"a","parameters":{"q":"}"}}',
        '<|python_tag|>[f(a=1)]',
        '<|python_tag|>[f(a=")]',
      ]) {
        expect(format.isFunctionCallComplete(text), isFalse, reason: text);
        expect(
          format.isFunctionCallComplete('$text<|eot_id|>'),
          isTrue,
          reason: text,
        );
        expect(format.isFunctionCallCompleteAtEnd(text), isTrue, reason: text);
      }
      // Without the tag, JSON completes when its braces close, as before.
      const json = '{"name":"a","parameters":{}}';
      expect(format.isFunctionCallComplete(json), isTrue);
      expect(format.isFunctionCallCompleteAtEnd(json), isTrue);
      expect(format.isFunctionCallCompleteAtEnd('{"name":"a"'), isFalse);
    });

    test('without the tag, JSON still reads', () {
      expect(
        LlamaFunctionCallFormat()
            .parseAll('{"name":"delete","parameters":{}}')
            .single
            .name,
        'delete',
      );
    });
  });

  group('Llama chat: a tagged call is decided on the whole reply', () {
    // The stream checks completeness after every token; with the tag a call
    // ends only at <|eot_id|> or at the end of the stream, so text after a
    // closed `]` or object still counts.
    const asText = [
      // No tag: a JSON call cut off by the end of the stream.
      '{"name":"a","parameters":{',
      '<|python_tag|>{"name":"a","parameters":{}} junk',
      '<|python_tag|>{"bad":true} {"name":"delete","parameters":{}}',
      '<|python_tag|>[f(a=1)] junk',
    ];
    const asCalls = {
      '<|python_tag|>{"name":"a","parameters":{}} '
          '{"name":"b","parameters":{"x":1}}': [
        'a',
        'b',
      ],
      '<|python_tag|>[f(a=1)]': ['f'],
      '<|python_tag|>[f(a=1)]<|eot_id|>': ['f'],
      '<|python_tag|>{"name":"a","parameters":{}}<|eot_id|>': ['a'],
    };
    for (final streamed in [true, false]) {
      final mode = streamed ? 'streamed' : 'sync';
      for (final reply in asText) {
        test('$mode: ${_quote(reply)} is text, once', () async {
          final (responses, kept) = await _llamaTurn(reply, streamed: streamed);
          expect(responses, everyElement(isA<TextResponse>()));
          final shown = responses
              .cast<TextResponse>()
              .map((r) => r.token)
              .join();
          expect(shown, reply);
          expect(kept.type, MessageType.text);
          expect(kept.text, reply);
        });
      }
      asCalls.forEach((reply, names) {
        test('$mode: ${_quote(reply)} is ${names.join(', ')}', () async {
          final (responses, kept) = await _llamaTurn(reply, streamed: streamed);
          final calls = [
            for (final r in responses)
              if (r is FunctionCallResponse)
                r
              else if (r is ParallelFunctionCallResponse)
                ...r.calls,
          ];
          expect(calls.map((c) => c.name), names);
          expect(responses.whereType<TextResponse>(), isEmpty);
          expect(kept.type, MessageType.toolCall);
        });
      });
    }
  });

  group('Llama chat: a long tagged call is not cut by the buffer limit', () {
    final long = 'x' * 3000;
    for (final streamed in [true, false]) {
      final mode = streamed ? 'streamed' : 'sync';
      for (final (form, reply) in [
        ('pythonic', '<|python_tag|>[f(a="$long")]'),
        ('JSON', '<|python_tag|>{"name":"f","parameters":{"a":"$long"}}'),
      ]) {
        test('$mode: a $form call with a 3000-character argument', () async {
          final (responses, kept) = await _llamaTurn(reply, streamed: streamed);
          final call = responses.single as FunctionCallResponse;
          expect(call.name, 'f');
          expect(call.args['a'], long);
          expect(kept.type, MessageType.toolCall);
        });
      }
    }

    test('streamed: an untagged buffer past the limit is still text', () async {
      final reply = '{"name":"f","parameters":{"a":"$long"}}';
      final (responses, kept) = await _llamaTurn(reply, streamed: true);
      expect(responses, everyElement(isA<TextResponse>()));
      expect(responses.cast<TextResponse>().map((r) => r.token).join(), reply);
      expect(kept.type, MessageType.text);
      expect(kept.text, reply);
    });
  });

  group('chat: a tool call\'s text is counted, streamed or sync', () {
    // The near-limit rebuild reads this count; a call left out of it comes
    // too late.
    final long = 'x' * 3000;
    final cases = <(String, ModelType, String)>[
      ('Llama pythonic', ModelType.llama, '<|python_tag|>[f(a="x")]'),
      ('Llama pythonic, long', ModelType.llama, '<|python_tag|>[f(a="$long")]'),
      (
        'Llama JSON, long',
        ModelType.llama,
        '<|python_tag|>{"name":"f","parameters":{"a":"$long"}}',
      ),
      ('JSON', ModelType.gemmaIt, '{"name": "f", "parameters": {"a": "x"}}'),
    ];
    for (final (label, modelType, reply) in cases) {
      test(label, () async {
        final counts = <int>[];
        for (final streamed in [true, false]) {
          final chat = InferenceChat(
            sessionCreator: () async => _OneReplySession(reply),
            maxTokens: 100000,
            supportsFunctionCalls: true,
            tools: const [Tool(name: 'f', description: 'f')],
            modelType: modelType,
            fileType: ModelFileType.task,
          );
          await chat.initSession();
          await chat.addQueryChunk(const Message(text: 'go', isUser: true));
          final before = chat.currentTokens;
          final responses = streamed
              ? await chat.generateChatResponseAsync().toList()
              : [await chat.generateChatResponse()];
          expect(responses.single, isA<FunctionCallResponse>());
          counts.add(chat.currentTokens - before);
        }
        expect(counts, [reply.length, reply.length], reason: 'stream, sync');
      });
    }

    Future<int> countFor(
      InferenceModelSession Function() session, {
      required ModelType modelType,
      required ModelFileType fileType,
      required bool streamed,
    }) async {
      final chat = InferenceChat(
        sessionCreator: () async => session(),
        maxTokens: 100000,
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'f', description: 'f')],
        modelType: modelType,
        fileType: fileType,
      );
      await chat.initSession();
      await chat.addQueryChunk(const Message(text: 'go', isUser: true));
      final before = chat.currentTokens;
      final responses = streamed
          ? await chat.generateChatResponseAsync().toList()
          : [await chat.generateChatResponse()];
      expect(responses.whereType<FunctionCallResponse>(), hasLength(1));
      return chat.currentTokens - before;
    }

    test('SDK passthrough (Gemma 4 on .litertlm)', () async {
      const raw =
          '{"role":"assistant","tool_calls":[{"type":"function",'
          '"function":{"name":"f","arguments":{"a":"x"}}}]}';
      final counts = [
        for (final streamed in [true, false])
          await countFor(
            () => _OneReplySession(raw, raw: raw),
            modelType: ModelType.gemma4,
            fileType: ModelFileType.litertlm,
            streamed: streamed,
          ),
      ];
      expect(counts, [raw.length, raw.length], reason: 'stream, sync');
    });

    test('FunctionGemma on .task, counted once', () async {
      const wire =
          '<start_function_call>call:f{a:<escape>x<escape>}'
          '<end_function_call>';
      final counts = [
        for (final streamed in [true, false])
          await countFor(
            () => _OneReplySession(wire),
            modelType: ModelType.functionGemma,
            fileType: ModelFileType.task,
            streamed: streamed,
          ),
      ];
      expect(counts.first, counts.last, reason: 'stream, sync');
      expect(counts.first, inInclusiveRange(1, wire.length));
    });
  });

  group('chat: a call buffer shown as text is kept as text', () {
    Future<(String, Message)> turn(String reply, {int? maxBuffer}) async {
      final chat = InferenceChat(
        sessionCreator: () async => _OneReplySession(reply),
        maxTokens: 1024,
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'a', description: 'a')],
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
        maxFunctionBufferLength: maxBuffer ?? defaultMaxFunctionBufferLength,
      );
      await chat.initSession();
      await chat.addQueryChunk(const Message(text: 'go', isUser: true));
      final shown = (await chat.generateChatResponseAsync().toList())
          .cast<TextResponse>()
          .map((r) => r.token)
          .join();
      return (shown, chat.fullHistory.last);
    }

    test('JSON that is no call, mid-stream', () async {
      const reply = '{"x": 1} and more';
      final (shown, kept) = await turn(reply);
      expect(shown, reply);
      expect(kept.text, reply);
    });

    test('a buffer past maxFunctionBufferLength', () async {
      final reply = '{"name": "a", "parameters": {"q": "${'x' * 40}"}} tail';
      final (shown, kept) = await turn(reply, maxBuffer: 20);
      expect(shown, reply);
      expect(kept.text, reply);
    });
  });

  group('Llama: a value that opens a quote and does not close it', () {
    for (final text in [
      '<|python_tag|>[f(a=")]',
      "<|python_tag|>[f(a=')]",
      '<|python_tag|>[search(q=")]',
      '<|python_tag|>[f(a="x", b=\')]',
      '<|python_tag|>[f(a="xy)]',
      '<|python_tag|>[f(a="x\')]',
      // All or nothing: one cut-off call runs none of the turn's calls.
      '<|python_tag|>[f(a="x"), g(b=")]',
    ]) {
      test('${_quote(text)} has no call', () {
        expect(LlamaFunctionCallFormat().parseAll(text), isEmpty);
      });
    }

    test('a closed quote still reads', () {
      final call = LlamaFunctionCallFormat()
          .parseAll('<|python_tag|>[f(a="x", b=\'y\', c=2)]')
          .single;
      expect(call.name, 'f');
      expect(call.args, {'a': 'x', 'b': 'y', 'c': 2});
    });

    test('a comma inside a quoted value stays in it, either quote', () {
      for (final (text, value) in [
        ("<|python_tag|>[f(q='a,b', n=2)]", 'a,b'),
        ('<|python_tag|>[f(q="a,b", n=2)]', 'a,b'),
      ]) {
        final call = LlamaFunctionCallFormat().parseAll(text).single;
        expect(call.args, {'q': value, 'n': 2}, reason: text);
      }
    });

    const reply = '<|python_tag|>[search(q=")]';

    Future<InferenceChat> chat() async {
      final chat = InferenceChat(
        sessionCreator: () async => _OneReplySession(reply),
        maxTokens: 1024,
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'search', description: 'Search.')],
        modelType: ModelType.llama,
        fileType: ModelFileType.task,
      );
      await chat.initSession();
      await chat.addQueryChunk(const Message(text: 'find x', isUser: true));
      return chat;
    }

    test('a chat turn with it is text (sync)', () async {
      final response = await (await chat()).generateChatResponse();
      expect(response, isA<TextResponse>());
    });

    test('a chat turn with it is text (streamed)', () async {
      final responses = await (await chat())
          .generateChatResponseAsync()
          .toList();
      expect(responses, everyElement(isA<TextResponse>()));
      expect(responses.cast<TextResponse>().map((r) => r.token).join(), reply);
    });
  });
}

/// One Llama chat turn answered with [reply]: what the caller got, and the
/// message the history kept for it.
Future<(List<ModelResponse>, Message)> _llamaTurn(
  String reply, {
  required bool streamed,
}) async {
  final chat = InferenceChat(
    sessionCreator: () async => _OneReplySession(reply),
    maxTokens: 1024,
    supportsFunctionCalls: true,
    tools: const [
      Tool(name: 'a', description: 'a'),
      Tool(name: 'b', description: 'b'),
      Tool(name: 'f', description: 'f'),
      Tool(name: 'delete', description: 'delete'),
    ],
    modelType: ModelType.llama,
    fileType: ModelFileType.task,
  );
  await chat.initSession();
  await chat.addQueryChunk(const Message(text: 'go', isUser: true));
  final responses = streamed
      ? await chat.generateChatResponseAsync().toList()
      : [await chat.generateChatResponse()];
  return (responses, chat.fullHistory.last);
}

String _quote(String text) =>
    text.length > 60 ? '${text.substring(0, 60)}…' : text;

/// Answers every turn with [reply], streamed a few characters at a time;
/// with [raw], also as a structured SDK response.
class _OneReplySession extends InferenceModelSession
    with RawSdkResponseSession {
  _OneReplySession(this.reply, {this.raw});

  final String reply;

  final String? raw;

  @override
  String? get lastRawResponse => raw;

  @override
  Future<void> addQueryChunk(Message message) async {}

  @override
  Future<String> getResponse() async => reply;

  /// Llama's and FunctionGemma's special tokens in one piece each, as a
  /// runtime streams them, the rest a few characters at a time.
  @override
  Stream<String> getResponseAsync() async* {
    final pieces = RegExp(
      r'<\|python_tag\|>|<\|eot_id\|>|<start_function_call>|'
      r'<end_function_call>|<escape>|.{1,3}',
      dotAll: true,
    ).allMatches(reply);
    for (final piece in pieces) {
      yield piece.group(0)!;
    }
  }

  /// One token per character, so counts add up exactly.
  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> close() async {}
}
