import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// How core's chat prompt formatting renders a tool call's
/// [Message.narration]: before the call, in the same model turn, where the
/// family's template puts text before a call; left out for Gemma 4 and Llama.
void main() {
  const call = '{"name":"get_weather","parameters":{"city":"Paris"}}';
  final said = Message.toolCall(text: call, narration: 'Let me check.');
  final silent = Message.toolCall(text: call);

  String render(Message m, ModelType type, ModelFileType fileType) =>
      m.transformToChatPrompt(type: type, fileType: fileType);

  group('.bin', () {
    const bin = ModelFileType.binary;
    final expected = <ModelType, String>{
      ModelType.general:
          '<start_of_turn>model\nLet me check.\n$call<end_of_turn>',
      ModelType.phi: '<start_of_turn>model\nLet me check.\n$call<end_of_turn>',
      ModelType.gemmaIt: 'Let me check.\n$call<end_of_turn>\n',
      ModelType.qwen: 'Let me check.\n$call<|im_end|>\n',
      ModelType.qwen3: 'Let me check.\n$call<|im_end|>\n',
      ModelType.qwen35: 'Let me check.\n$call<|im_end|>\n',
      ModelType.deepSeek: 'Let me check.\n$call',
      ModelType.hammer: 'Let me check.\n$call',
      ModelType.functionGemma: 'Let me check.$call<end_of_turn>\n',
      ModelType.gemma4: '$call<turn|>\n',
      ModelType.llama: call,
    };

    test('every model type has a case', () {
      expect(expected.keys.toSet(), ModelType.values.toSet());
    });

    for (final MapEntry(key: type, value: text) in expected.entries) {
      test('$type', () {
        expect(render(said, type, bin), text);
      });
    }

    test('no narration, or an empty one, renders the call alone', () {
      final empty = Message.toolCall(text: call, narration: '');
      for (final type in ModelType.values) {
        expect(
          render(silent, type, bin),
          isNot(contains('Let me check.')),
          reason: '$type',
        );
        expect(render(empty, type, bin), render(silent, type, bin));
      }
    });

    test('only a toolCall message has a narration', () {
      expect(
        () => Message(text: 'Hi.', narration: 'Let me check.'),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => said.copyWith(type: MessageType.text),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('raw formats', () {
    for (final fileType in [ModelFileType.task, ModelFileType.builtIn]) {
      test('$fileType puts it before the call in the turn text', () {
        expect(
          render(said, ModelType.general, fileType),
          'Let me check.\n$call',
        );
        expect(render(said, ModelType.qwen3, fileType), 'Let me check.\n$call');
        expect(render(said, ModelType.gemma4, fileType), call);
        expect(render(said, ModelType.llama, fileType), call);
      });
    }

    test('FunctionGemma: .task is formatted by hand, built-in AI is raw', () {
      expect(
        render(said, ModelType.functionGemma, ModelFileType.task),
        'Let me check.$call<end_of_turn>\n',
      );
      expect(
        render(said, ModelType.functionGemma, ModelFileType.builtIn),
        'Let me check.$call',
      );
    });

    for (final fileType in [
      ModelFileType.litertlm,
      ModelFileType.onnx,
      ModelFileType.gguf,
    ]) {
      test('$fileType leaves it to the engine', () {
        for (final type in ModelType.values) {
          expect(render(said, type, fileType), call, reason: '$type');
        }
      });
    }
  });

  group('transformToReplayPrompt', () {
    String replay(Message m, ModelType type, ModelFileType fileType) =>
        m.transformToReplayPrompt(type: type, fileType: fileType);

    for (final fileType in [
      ModelFileType.litertlm,
      ModelFileType.onnx,
      ModelFileType.gguf,
    ]) {
      test('$fileType places it by family, as .task does', () {
        final expected = <ModelType, String>{
          ModelType.general: 'Let me check.\n$call',
          ModelType.phi: 'Let me check.\n$call',
          ModelType.gemmaIt: 'Let me check.\n$call',
          ModelType.qwen: 'Let me check.\n$call',
          ModelType.qwen3: 'Let me check.\n$call',
          ModelType.qwen35: 'Let me check.\n$call',
          ModelType.deepSeek: 'Let me check.\n$call',
          ModelType.hammer: 'Let me check.\n$call',
          ModelType.functionGemma: 'Let me check.$call',
          ModelType.gemma4: call,
          ModelType.llama: call,
        };
        expect(expected.keys.toSet(), ModelType.values.toSet());
        for (final MapEntry(key: type, value: text) in expected.entries) {
          expect(replay(said, type, fileType), text, reason: '$type');
          expect(replay(silent, type, fileType), call, reason: '$type');
        }
      });
    }

    test('every other file type and message is transformToChatPrompt', () {
      final user = Message.text(text: 'Hi', isUser: true);
      final result = Message.toolResponse(
        toolName: 'get_weather',
        response: const {'temp': 21},
      );
      for (final fileType in ModelFileType.values) {
        for (final type in ModelType.values) {
          for (final m in [user, result]) {
            expect(
              replay(m, type, fileType),
              render(m, type, fileType),
              reason: '$fileType $type ${m.type}',
            );
          }
        }
      }
      for (final fileType in [
        ModelFileType.task,
        ModelFileType.builtIn,
        ModelFileType.binary,
      ]) {
        for (final type in ModelType.values) {
          expect(
            replay(said, type, fileType),
            render(said, type, fileType),
            reason: '$fileType $type',
          );
        }
      }
    });
  });
}
