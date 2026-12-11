// The legacy createSession lane is what these tests check.
// ignore_for_file: deprecated_member_use

import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_edge_ai/engine.dart' show ModelType;
import 'package:flutter_edge_ai_mediapipe/pigeon.g.dart';
import 'package:flutter_edge_ai_mediapipe/src/mobile/mobile_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';

const _closeModel =
    'dev.flutter.pigeon.flutter_gemma_mediapipe.PlatformService.closeModel';
const _createSession =
    'dev.flutter.pigeon.flutter_gemma_mediapipe.PlatformService.createSession';
const _closeSession =
    'dev.flutter.pigeon.flutter_gemma_mediapipe.PlatformService.closeSession';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a model whose close has started creates no session; isClosed once '
      'the close has ended', () async {
    const codec = PlatformService.pigeonChannelCodec;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
          _closeModel,
          (message) async => codec.encodeMessage(<Object?>[null]),
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(_closeModel, null),
    );
    final model = MobileInferenceModel(
      maxTokens: 1024,
      onClose: () {},
      modelType: ModelType.gemmaIt,
    );
    expect(model.isClosed, isFalse);

    final closing = model.close();
    await expectLater(model.createSession(), throwsStateError);
    await closing;
    expect(model.isClosed, isTrue);
  });

  test('the native model is released before the close listeners fire, and a '
      'second close() waits for it', () async {
    // Core builds the next model once the listeners fire, and the native side
    // holds one model: a closeModel landing after that build would take the
    // new model down with it.
    const codec = PlatformService.pigeonChannelCodec;
    final nativeClose = Completer<void>();
    var nativeCloseCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(_closeModel, (message) async {
          nativeCloseCalls++;
          await nativeClose.future;
          return codec.encodeMessage(<Object?>[null]);
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(_closeModel, null),
    );
    final model = MobileInferenceModel(
      maxTokens: 1024,
      onClose: () {},
      modelType: ModelType.gemmaIt,
    );
    var listenerFired = false;
    model.addCloseListener(() => listenerFired = true);

    final first = model.close();
    var secondDone = false;
    final second = model.close().then((_) => secondDone = true);
    await pumpEventQueue();
    expect(nativeCloseCalls, 1);
    expect(listenerFired, isFalse, reason: 'the native model is not gone yet');
    expect(secondDone, isFalse, reason: 'a second close() joins the first');

    nativeClose.complete();
    await Future.wait([first, second]);
    expect(listenerFired, isTrue);
    expect(nativeCloseCalls, 1);
  });
  test('a createSession whose platform create ends after the model\'s close '
      'started closes that native session and fails', () async {
    const codec = PlatformService.pigeonChannelCodec;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final created = Completer<void>();
    final calls = <String>[];
    messenger
      ..setMockMessageHandler(_createSession, (message) async {
        calls.add('createSession');
        await created.future;
        return codec.encodeMessage(<Object?>[null]);
      })
      ..setMockMessageHandler(_closeSession, (message) async {
        calls.add('closeSession');
        return codec.encodeMessage(<Object?>[null]);
      })
      ..setMockMessageHandler(_closeModel, (message) async {
        calls.add('closeModel');
        return codec.encodeMessage(<Object?>[null]);
      });
    addTearDown(() {
      for (final name in [_createSession, _closeSession, _closeModel]) {
        messenger.setMockMessageHandler(name, null);
      }
    });
    final model = MobileInferenceModel(
      maxTokens: 1024,
      onClose: () {},
      modelType: ModelType.gemmaIt,
    );

    final creating = expectLater(model.createSession(), throwsStateError);
    await pumpEventQueue();
    final closing = model.close();
    // The platform create takes its time: the model's close waits for it.
    await pumpEventQueue();
    expect(calls, ['createSession']);
    created.complete();
    await creating;
    await closing;
    expect(model.session, isNull);
    expect(calls, ['createSession', 'closeSession', 'closeModel']);
  });

  test('a legacy session whose native close failed does not keep the next '
      'createSession from creating one', () async {
    const codec = PlatformService.pigeonChannelCodec;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var creates = 0;
    var failClose = true;
    messenger
      ..setMockMessageHandler(_createSession, (message) async {
        creates++;
        return codec.encodeMessage(<Object?>[null]);
      })
      ..setMockMessageHandler(_closeSession, (message) async {
        if (failClose) {
          failClose = false;
          return codec.encodeMessage(<Object?>['boom', 'close failed', null]);
        }
        return codec.encodeMessage(<Object?>[null]);
      })
      ..setMockMessageHandler(
        _closeModel,
        (message) async => codec.encodeMessage(<Object?>[null]),
      );
    addTearDown(() {
      for (final name in [_createSession, _closeSession, _closeModel]) {
        messenger.setMockMessageHandler(name, null);
      }
    });
    final model = MobileInferenceModel(
      maxTokens: 1024,
      onClose: () {},
      modelType: ModelType.gemmaIt,
    );

    final first = await model.createSession();
    await expectLater(first.close(), throwsA(isA<PlatformException>()));
    final second = await model.createSession();
    expect(second, isNot(same(first)));
    expect(model.session, same(second));
    expect(creates, 2);
    await model.close();
  });
}
