import 'dart:ffi';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmBindings, LiteRtLmConversationConfig;
import 'package:litertlm_dart/internal.dart' show MediaOrder, Sampler;
import 'package:litertlm_dart/src/bundle/litertlm_bundle_sampler.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/runtime/preserve_thinking.dart';
import 'package:litertlm_dart/src/runtime/types.dart' show BundleSampler;
import 'package:test/test.dart';

const _reads = '{%- set p = preserve_thinking | default(false) -%}';

void main() {
  Map<String, Object?> context(
    Map<String, Object?> extra, {
    String? template = _reads,
    bool filter = false,
  }) => withPreserveThinkingDefault(
    extra,
    template: template,
    filterChannelContent: filter,
  );

  test('adds true where the template reads it and thoughts stay cached', () {
    expect(context(const {'a': 1}), {'preserve_thinking': true, 'a': 1});
  });

  test("keeps the caller's false", () {
    expect(context(const {'preserve_thinking': false}), {
      'preserve_thinking': false,
    });
  });

  test('adds nothing where thoughts are filtered out', () {
    expect(context(const {}, filter: true), isEmpty);
  });

  test('adds nothing where the template does not read it', () {
    expect(context(const {}, template: '{{ messages }}'), isEmpty);
    expect(context(const {}, template: null), isEmpty);
  });

  test(
    'the client creates a conversation with it from the bundle template',
    () async {
      final setFilter =
          NativeCallable<
            UnsignedInt Function(Pointer<LiteRtLmConversationConfig>, Bool)
          >.isolateLocal(
            (Pointer<LiteRtLmConversationConfig> _, bool _) => 0,
            exceptionalReturn: 1,
          );
      addTearDown(setFilter.close);
      final client = LiteRtLmFfiClient()
        ..bindingsForTest = LiteRtLmBindings.fromLookup(
          <T extends NativeType>(String name) =>
              setFilter.nativeFunction.cast(),
        )
        ..acceptBundleSamplerRead(
          const BundleSamplerRead(BundleSampler(), jinjaTemplate: _reads),
        )
        ..structuredCreateForTest = (_, _) async => Pointer.fromAddress(0x7000);
      await client.createConversationHandle(
        sampling: const Sampler(
          temperature: 0,
          topK: 1,
          topP: 1,
          randomSeed: 0,
        ),
        samplingExplicit: true,
        multimodalOrder: MediaOrder.imagesAudioText,
        filterChannelContent: false,
      );
      expect(
        client.lastCreateExtraContextForTest,
        '{"preserve_thinking":true}',
      );
    },
  );
}
