// On the MediaTek NPU every turn runs in a fresh conversation that replays
// the history, which is right only while the replayed prompt fits one prefill
// chunk (LiteRT-LM #4256). These hold the warning a longer prompt gets.
import 'package:litertlm_dart/src/ffi/open_session_backing.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:litertlm_dart/src/runtime/types.dart';
import 'package:test/test.dart';

void main() {
  group('liteRtLmLargestPrefillChunk', () {
    test('reads the largest prefill signature', () {
      expect(liteRtLmLargestPrefillChunk(['decode', 'prefill_128']), 128);
      expect(
        liteRtLmLargestPrefillChunk(['prefill_128', 'decode', 'prefill_1024']),
        1024,
      );
      expect(liteRtLmLargestPrefillChunk(['prefill_mask_256']), 256);
    });

    test('falls back to 128 when no signature names a chunk', () {
      expect(liteRtLmLargestPrefillChunk([]), liteRtLmDefaultPrefillChunk);
      expect(
        liteRtLmLargestPrefillChunk(['decode', 'prefill']),
        liteRtLmDefaultPrefillChunk,
      );
      expect(liteRtLmDefaultPrefillChunk, 128);
    });
  });

  group('FreshConversationPromptWarning', () {
    test('fires once, for the first prompt above the chunk', () {
      final warning = FreshConversationPromptWarning(128);
      expect(warning.noteTurn(100), isNull);
      expect(warning.noteTurn(128), isNull);
      expect(warning.warned, isFalse);
      final note = warning.noteTurn(529);
      expect(note, contains('WARNING'));
      expect(note, contains('LiteRT-LM #4256'));
      expect(note, contains('a prompt of 529 tokens'));
      expect(note, contains('longer than 128 tokens'));
      expect(note, contains('CPU or the GPU'));
      expect(warning.warned, isTrue);
      expect(warning.noteTurn(600), isNull);
      expect(warning.noteTurn(50), isNull);
    });
  });

  group('liteRtLmFreshConversationPromptWarning', () {
    test('only a model on the MediaTek NPU gets one', () async {
      final warned = <(BackendKind?, NpuStack?)>{};
      for (final backend in [...BackendKind.values, null]) {
        for (final vendor in [...NpuStack.values, null]) {
          var read = false;
          final warning = await liteRtLmFreshConversationPromptWarning(
            backend: backend,
            npuVendor: vendor,
            signatureKeys: () async {
              read = true;
              return const ['decode', 'prefill_128'];
            },
          );
          if (warning != null) {
            warned.add((backend, vendor));
            expect(warning.chunk, 128);
          }
          // The bundle is read only where the warning applies.
          expect(read, warning != null);
        }
      }
      expect(warned, {(BackendKind.npu, NpuStack.mediatek)});
    });
  });
}
