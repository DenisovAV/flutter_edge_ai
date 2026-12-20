import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

import 'ffi_test_support.dart';

FfiInferenceModel _model({ModelType type = ModelType.gemma4}) {
  final model = ffiModelForClient(
    ffiClient: LiteRtLmFfiClient(),
    maxTokens: 1024,
    modelType: type,
    activeBackend: PreferredBackend.cpu,
    supportImage: true,
    onClose: () {},
  );
  addTearDown(model.close);
  return model;
}

void main() {
  test('each conversation gets its own per-image budget', () async {
    final model = _model();
    for (final budget in [140, null, 70]) {
      final session =
          await model.openSession(visualTokenBudget: budget)
              as FfiInferenceModelSession;
      expect(
        conversationConfig(session.conversation).visualTokenBudget,
        budget,
      );
    }
  });

  test('a chat keeps its budget when it rebuilds its session', () async {
    final chat = await _model().openChat(
      visualTokenBudget: 70,
      supportImage: true,
    );
    final first = chat.session as FfiInferenceModelSession;
    await chat.clearHistory(
      replayHistory: const [Message(text: 'Hi', isUser: true)],
    );
    final rebuilt = chat.session as FfiInferenceModelSession;

    expect(rebuilt, isNot(same(first)));
    for (final session in [first, rebuilt]) {
      expect(conversationConfig(session.conversation).visualTokenBudget, 70);
    }
  });

  test('a session that disables images refuses a budget', () async {
    await expectLater(
      _model().openSession(enableVisionModality: false, visualTokenBudget: 140),
      throwsArgumentError,
    );
  });

  test('other model families refuse an explicit budget', () async {
    await expectLater(
      _model(type: ModelType.gemmaIt).openSession(visualTokenBudget: 140),
      throwsUnsupportedError,
    );
  });
}
