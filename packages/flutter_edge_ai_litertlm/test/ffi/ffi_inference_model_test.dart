// The decider SPI (OptionScorer, DeciderUnsupportedException) is @experimental;
// openOptionScorer is @protected (core's decider calls it), and these tests
// call it directly.
// ignore_for_file: experimental_member_use, invalid_use_of_protected_member

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:flutter_edge_ai_litertlm/src/litertlm_decision_section.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

import '../litertlm_container_fixture.dart';
import 'ffi_test_support.dart';

void main() {
  test('FfiInferenceModel exposes the backend initialized by the runtime', () {
    final model = ffiModelForClient(
      ffiClient: LiteRtLmFfiClient(),
      maxTokens: 2048,
      modelType: ModelType.gemmaIt,
      activeBackend: PreferredBackend.gpu,
      onClose: () {},
    );

    expect(model.activeBackend, PreferredBackend.gpu);
  });

  group('readDecisionSection', () {
    FfiInferenceModel modelWith(LitetuneDecisionRead? read) =>
        ffiModelForClient(
          ffiClient: LiteRtLmFfiClient(),
          maxTokens: 2048,
          modelType: ModelType.gemmaIt,
          activeBackend: PreferredBackend.cpu,
          decisionRead: read,
          onClose: () {},
        );

    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('ffi_decision'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('returns the payload read when the model was loaded', () async {
      const payload = '{"contract_version":1}';
      final file = File('${dir.path}/model.litertlm')
        ..writeAsBytesSync(
          litertlmContainer(
            [(type: 1, modelType: null, bytes: utf8.encode(payload))],
            items: {
              0: {'name': litetuneDecisionSectionName},
            },
          ),
        );
      final read = await LitetuneDecisionRead.read(file.path);
      expect(await modelWith(read).readDecisionSection(), payload);
    });

    test('rethrows the error the load-time read captured', () async {
      final read = await LitetuneDecisionRead.read(
        '${dir.path}/missing.litertlm',
      );
      await expectLater(
        modelWith(read).readDecisionSection(),
        throwsA(same(read.error)),
      );
    });

    test('a model built without reading its file refuses by name', () async {
      await expectLater(
        modelWith(null).readDecisionSection(),
        throwsA(
          isA<DeciderUnsupportedException>().having(
            (e) => e.message,
            'message',
            startsWith('This model was built without reading its file'),
          ),
        ),
      );
    });
  });

  group('openOptionScorer', () {
    FfiInferenceModel modelOn(PreferredBackend? backend) => ffiModelForClient(
      ffiClient: LiteRtLmFfiClient(),
      maxTokens: 2048,
      modelType: ModelType.gemmaIt,
      activeBackend: backend,
      onClose: () {},
    );

    for (final backend in [PreferredBackend.cpu, PreferredBackend.gpu]) {
      test('opens a scorer on ${backend.name}', () async {
        final scorer = await modelOn(backend).openOptionScorer();
        expect(scorer, isA<OptionScorer>());
        await scorer.close();
      });
    }

    test('refuses the NPU by name', () async {
      await expectLater(
        modelOn(PreferredBackend.npu).openOptionScorer(),
        throwsA(
          isA<DeciderUnsupportedException>().having(
            (e) => e.message,
            'message',
            allOf(contains('NPU'), contains('rolls back one token only')),
          ),
        ),
      );
    });

    test('refuses a model that does not report its backend', () async {
      await expectLater(
        modelOn(null).openOptionScorer(),
        throwsA(
          isA<DeciderUnsupportedException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('does not report its backend'),
              contains('PreferredBackend.cpu'),
            ),
          ),
        ),
      );
    });
  });

  test('isClosed is true once the close has ended', () async {
    final model = ffiModelForClient(
      ffiClient: LiteRtLmFfiClient(),
      maxTokens: 2048,
      modelType: ModelType.gemmaIt,
      activeBackend: PreferredBackend.cpu,
      onClose: () {},
    );
    expect(model.isClosed, isFalse);

    final closing = model.close();
    expect(model.isClosed, isFalse);
    await closing;
    expect(model.isClosed, isTrue);
  });

  test('a native shutdown that times out is tried again by the same close, '
      'said in release builds; the listeners run once it has freed the '
      'engine, and a second close joins it', () async {
    final client = _FailingShutdownClient(failures: 35);
    var legacyCloses = 0;
    var listenerCloses = 0;
    final model = ffiModelForClient(
      ffiClient: client,
      maxTokens: 2048,
      modelType: ModelType.gemmaIt,
      activeBackend: PreferredBackend.cpu,
      onClose: () => legacyCloses++,
    )..addCloseListener(() => listenerCloses++);

    final printed = <String>[];
    await runZoned(
      () async {
        final first = model.close();
        final second = model.close();
        await first;
        await second;
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => printed.add(line),
      ),
    );

    expect(client.attempts, 36, reason: 'no cap: tried until freed');
    expect(printed, contains(contains('Trying again (attempt 36).')));
    expect(legacyCloses, 1);
    expect(listenerCloses, 1);
    await model.close();
    expect(
      client.attempts,
      36,
      reason: 'a later close joins, it does not retry',
    );
  });
}

final class _FailingShutdownClient extends LiteRtLmFfiClient {
  _FailingShutdownClient({required this.failures});

  final int failures;
  int attempts = 0;

  @override
  Future<void> shutdown() async {
    attempts++;
    if (attempts <= failures) {
      throw TimeoutException('native turn did not end');
    }
  }
}
