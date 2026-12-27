// A maxTokens below the model's baked `kv_cache_max_len` (1024 for every
// supported .litertlm model) underflows the native KV-cache resize and
// DYNAMIC_UPDATE_SLICE fails at generation (#318; Pixel 8a, Gemma 4 E2B, CPU:
// 100/256/512 fail, 1024/4096 work). `contextTokensFor` raises any value below
// the floor up to it on the CPU and the GPU; an NPU bundle is compiled for one
// cache_length, which can be below it (896 for a Gemma 3 Qualcomm build,
// LiteRT-LM#3508), so the NPU keeps the caller's number.
@TestOn('vm')
library;

import 'package:litertlm_dart/internal_io.dart';
import 'package:test/test.dart';

void main() {
  group('contextTokensFor', () {
    test('raises a value below 1024 to it on the CPU and the GPU, and keeps '
        'the rest', () {
      expect(minCpuGpuContextTokens, 1024);
      for (final backend in [BackendKind.cpu, BackendKind.gpu]) {
        for (final (asked, sent) in [
          (0, 1024),
          (1, 1024),
          (100, 1024),
          (512, 1024),
          (1023, 1024),
          (1024, 1024),
          (4096, 4096),
          (8192, 8192),
        ]) {
          expect(
            contextTokensFor(asked, backend),
            sent,
            reason: '$backend $asked',
          );
        }
      }
    });

    test('keeps every value on the NPU', () {
      for (final tokens in [1, 128, 512, 896, 1023, 1024, 4096]) {
        expect(contextTokensFor(tokens, BackendKind.npu), tokens);
      }
    });

    // The trap this pins: `BackendKind.npu` does not mean the NPU runs.
    // A generic bundle is never tried on the NPU, and a file the load plan
    // cannot read is tried npu -> gpu -> cpu (`ffiBackendFallbackOrder`), so an
    // NPU-sized context below the floor must NOT survive into the GPU and CPU
    // attempts — those are the engines the #318 floor exists for. A bundle
    // compiled for an NPU is tried on the NPU alone (`planLiteRtLmLoad`).
    // Resolving the clamp once from the REQUESTED backend (rather than per
    // attempt) is exactly the regression, and it is invisible on a device that
    // has an NPU.
    test(
      'a fallback from NPU re-applies the floor to the backends after it',
      () {
        const requested = 896; // the measured Gemma 3 Qualcomm cache_length
        final perAttempt = {
          // npu pinned on: this case is about the floor being skipped for npu
          // and applied to whatever follows it, which needs a three-backend
          // chain regardless of whether the test host ships an NPU dispatch.
          for (final backend in ffiBackendFallbackOrder(
            BackendKind.npu,
            npuAvailable: true,
          ))
            backend: contextTokensFor(requested, backend),
        };

        expect(perAttempt, {
          BackendKind.npu: 896,
          BackendKind.gpu: 1024,
          BackendKind.cpu: 1024,
        });
      },
    );

    test('a generic bundle compiled on the device for the NPU (NVIDIA '
        'TensorRT-RTX) bakes the CPU/GPU cache and gets the floor', () {
      expect(contextTokensFor(512, BackendKind.npu, genericBundle: true), 1024);
      expect(
        engineContextFor(
          asked: 512,
          declared: null,
          backend: BackendKind.npu,
          abi: 'linux_x64',
          genericBundle: true,
        ),
        (context: 1024, sent: 1024),
      );
      expect(
        engineContextFor(
          asked: null,
          declared: 512,
          backend: BackendKind.npu,
          abi: 'linux_x64',
          genericBundle: true,
        ),
        (context: 1024, sent: 1024),
      );
    });
  });

  // An engine created with no maxNumTokens leaves it to LiteRT-LM, as its
  // Kotlin API does. LiteRT-LM v0.19.1 (EngineSettings::MaybeUpdateAndValidate)
  // takes the bundle's LlmMetadata.max_num_tokens, else 4096, and a declared
  // value above 4096 on a GPU off Apple is 4096; the engine's own rules work
  // with that number.
  group('a context left to LiteRT-LM', () {
    test("LiteRT-LM's choice: the bundle's, else 4096; 4096 at most on a "
        'GPU off Apple', () {
      int rule(int? declared, BackendKind backend, String abi) =>
          liteRtLmDefaultContextTokens(
            declared: declared,
            backend: backend,
            abi: abi,
          );
      expect(rule(null, BackendKind.cpu, 'macos_arm64'), 4096);
      expect(rule(0, BackendKind.gpu, 'android_arm64'), 4096);
      expect(rule(2048, BackendKind.cpu, 'android_arm64'), 2048);
      expect(rule(32768, BackendKind.cpu, 'linux_x64'), 32768);
      expect(rule(32768, BackendKind.npu, 'android_arm64'), 32768);
      expect(rule(32768, BackendKind.gpu, 'android_arm64'), 4096);
      expect(rule(32768, BackendKind.gpu, 'windows_x64'), 4096);
      expect(rule(32768, BackendKind.gpu, 'macos_arm64'), 32768);
      expect(rule(32768, BackendKind.gpu, 'ios_arm64'), 32768);
    });

    test('nothing is sent unless the CPU/GPU floor raises the choice', () {
      expect(
        engineContextFor(
          asked: null,
          declared: null,
          backend: BackendKind.gpu,
          abi: 'macos_arm64',
        ),
        (context: 4096, sent: null),
      );
      expect(
        engineContextFor(
          asked: null,
          declared: 512,
          backend: BackendKind.cpu,
          abi: 'macos_arm64',
        ),
        (context: 1024, sent: 1024),
        reason: 'a bundle declaring less than the #318 floor',
      );
      expect(
        engineContextFor(
          asked: null,
          declared: 512,
          backend: BackendKind.npu,
          abi: 'android_arm64',
        ),
        (context: 512, sent: null),
      );
    });

    test('a value asked for is sent, after the floor', () {
      expect(
        engineContextFor(
          asked: 256,
          declared: 8192,
          backend: BackendKind.cpu,
          abi: 'macos_arm64',
        ),
        (context: 1024, sent: 1024),
      );
      expect(
        engineContextFor(
          asked: 2048,
          declared: null,
          backend: BackendKind.gpu,
          abi: 'android_arm64',
        ),
        (context: 2048, sent: 2048),
      );
    });
  });
}
