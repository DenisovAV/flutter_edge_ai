// OnnxHuggingFaceResolver resolves an ORT-GenAI model DIRECTORY from a Hugging
// Face repo: it lists the repo via the tree API, picks an execution-provider
// folder, and returns every file in it as a directory ResolvedHfModel. On web
// it returns a fileless (files == null) repo-id model. All HTTP is injected via
// the `fetch` seam — no network.

import 'dart:convert';

import 'package:flutter_edge_ai/engine.dart'
    show ModelFileType, PreferredBackend;
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart'
    show OnnxHuggingFaceResolver;
import 'package:flutter_edge_ai_onnx/src/runtime/android_gpu_family.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_execution_providers.dart';
import 'package:flutter_test/flutter_test.dart';

/// A repo shipping a CPU variant (with external `.onnx_data`) and a CUDA
/// variant, each a complete ORT-GenAI directory, plus a stray root README.
final _tree = jsonEncode([
  {'type': 'directory', 'path': 'cpu_and_mobile'},
  {
    'type': 'file',
    'path': 'cpu_and_mobile/cpu-int4/genai_config.json',
    'size': 9,
  },
  {'type': 'file', 'path': 'cpu_and_mobile/cpu-int4/model.onnx', 'size': 9},
  {
    'type': 'file',
    'path': 'cpu_and_mobile/cpu-int4/model.onnx_data',
    'size': 9,
  },
  {'type': 'file', 'path': 'cpu_and_mobile/cpu-int4/tokenizer.json', 'size': 9},
  {'type': 'file', 'path': 'cuda/cuda-int4/genai_config.json', 'size': 9},
  {'type': 'file', 'path': 'cuda/cuda-int4/model.onnx', 'size': 9},
  {'type': 'file', 'path': 'cuda/cuda-int4/tokenizer.json', 'size': 9},
  {'type': 'file', 'path': 'README.md', 'size': 9},
]);

/// A fetch seam that returns [body] and records the URL + headers it saw.
({
  OnnxHuggingFaceResolver make,
  List<Uri> urls,
  List<Map<String, String>> headers,
})
_resolver(String body, {String? variant}) {
  final urls = <Uri>[];
  final headers = <Map<String, String>>[];
  final r = OnnxHuggingFaceResolver(
    variant: variant,
    fetch: (u, h) async {
      urls.add(u);
      headers.add(h);
      return body;
    },
  );
  return (make: r, urls: urls, headers: headers);
}

void main() {
  test(
    'canResolve claims exactly ModelFileType.onnx; name/priority stable',
    () {
      const r = OnnxHuggingFaceResolver();
      expect(r.name, 'onnx-huggingface');
      expect(r.priority, 0);
      expect(r.canResolve('o/r', fileType: ModelFileType.onnx), isTrue);
      for (final t in ModelFileType.values) {
        if (t == ModelFileType.onnx) continue;
        expect(r.canResolve('o/r', fileType: t), isFalse, reason: '$t');
      }
      expect(r.canResolve('o/r'), isFalse);
    },
  );

  test(
    'native: picks the CPU variant, returns every folder file by bare name '
    '(incl. external .onnx_data), and hits the tree API with the token',
    () async {
      final h = _resolver(_tree);
      final r = await h.make.resolve(
        'org/repo',
        platform: 'macos',
        token: 'hf_abc',
      );

      expect(r.files, isNotNull);
      expect(r.files!.map((f) => f.name).toSet(), {
        'genai_config.json',
        'model.onnx',
        'model.onnx_data',
        'tokenizer.json',
      });
      expect(r.file, 'genai_config.json');
      expect(r.directoryName, 'org__repo__cpu_and_mobile__cpu-int4');
      // Primary URL is revision-pinned into the chosen folder.
      expect(
        r.url,
        'https://huggingface.co/org/repo/resolve/main/cpu_and_mobile/cpu-int4/'
        'genai_config.json',
      );
      // Tree API called once, with the auth header.
      expect(
        h.urls.single.toString(),
        contains('/api/models/org/repo/tree/main'),
      );
      expect(h.headers.single['Authorization'], 'Bearer hf_abc');
    },
  );

  test('native: a GPU request on Windows auto-picks the CPU variant (no GPU '
      'execution provider is bundled there) and notes the CPU EP', () async {
    final h = _resolver(_tree);
    final r = await h.make.resolve(
      'org/repo',
      platform: 'windows',
      preferredBackend: PreferredBackend.gpu,
    );
    // NOT the cuda folder, which no bundled runtime can load.
    expect(r.directoryName, 'org__repo__cpu_and_mobile__cpu-int4');
    expect(
      r.notes.any((n) => n.toLowerCase().contains('cpu execution-provider')),
      isTrue,
      reason: 'a release-visible note that the CPU EP variant was installed',
    );
  });

  /// A repo shaped like microsoft/Phi-3.5-mini-instruct-onnx plus a WebGPU
  /// export: CPU, CUDA, DirectML, a generic GPU folder and a WebGPU folder.
  final epTree = jsonEncode([
    for (final folder in [
      'cpu_and_mobile/cpu-int4',
      'cuda/cuda-int4',
      // A GPU export for a provider no build bundles; sorts before `gpu/`.
      'directml/directml-gpu-int4',
      'gpu/gpu-int4-awq-block-128',
      'webgpu/webgpu-int4',
    ]) ...[
      {'type': 'file', 'path': '$folder/genai_config.json'},
      {'type': 'file', 'path': '$folder/model.onnx'},
      {'type': 'file', 'path': '$folder/tokenizer.json'},
    ],
  ]);

  test(
    'native: once an Android GPU family is measured, a gpu install on '
    'that family takes the WebGPU folder, as the engine then loads it',
    () async {
      debugAndroidGpuFamily = 'mali';
      debugOnnxWebGpuMeasuredAndroid = {'mali'};
      addTearDown(() {
        debugAndroidGpuFamily = null;
        debugOnnxWebGpuMeasuredAndroid = null;
      });
      final r = await _resolver(epTree).make.resolve(
        'org/repo',
        platform: 'android',
        preferredBackend: PreferredBackend.gpu,
      );
      expect(r.directoryName, 'org__repo__webgpu__webgpu-int4');
    },
  );

  test('native: gpu on Android installs the CPU folder: WebGPU is off there '
      'until a GPU is measured', () async {
    final r = await _resolver(epTree).make.resolve(
      'org/repo',
      platform: 'android',
      preferredBackend: PreferredBackend.gpu,
    );
    expect(r.directoryName, 'org__repo__cpu_and_mobile__cpu-int4');
    expect(r.runtime.preferredBackend, PreferredBackend.cpu);
    expect(r.notes.join(' '), contains('WebGPU on Android is not enabled'));
  });

  for (final platform in ['macos']) {
    test('native: gpu on $platform picks the WebGPU folder first', () async {
      final r = await _resolver(epTree).make.resolve(
        'org/repo',
        platform: platform,
        preferredBackend: PreferredBackend.gpu,
      );
      expect(r.directoryName, 'org__repo__webgpu__webgpu-int4');
      expect(r.notes.join(' '), contains('WebGPU execution provider'));
    });
  }

  test('native: gpu on macOS without a WebGPU folder takes the generic GPU '
      'one, never CUDA or DirectML', () async {
    final tree = jsonEncode([
      for (final e in jsonDecode(epTree) as List)
        if (!(e['path'] as String).startsWith('webgpu/')) e,
    ]);
    final r = await _resolver(tree).make.resolve(
      'org/repo',
      platform: 'macos',
      preferredBackend: PreferredBackend.gpu,
    );
    expect(r.directoryName, 'org__repo__gpu__gpu-int4-awq-block-128');
  });

  test('native: gpu on macOS with only CPU and CUDA exports takes the CPU '
      'one and says a GPU load will try it on WebGPU', () async {
    final r = await _resolver(_tree).make.resolve(
      'org/repo',
      platform: 'macos',
      preferredBackend: PreferredBackend.gpu,
    );
    expect(r.directoryName, 'org__repo__cpu_and_mobile__cpu-int4');
    expect(r.notes.join(' '), contains('tries this export on WebGPU'));
  });

  test('native: provider labels are whole words — "input" is not an NPU '
      'export', () async {
    final r = await _resolver(
      jsonEncode([
        for (final folder in ['cpu-int4-input-fixed', 'cuda/cuda-int4']) ...[
          {'type': 'file', 'path': '$folder/genai_config.json'},
          {'type': 'file', 'path': '$folder/model.onnx'},
        ],
      ]),
    ).make.resolve('org/repo', platform: 'linux');
    expect(r.directoryName, 'org__repo__cpu-int4-input-fixed');
    expect(r.notes.join(' '), isNot(contains('may fail to load')));
  });

  test('native: a provider label followed by a digit is still that '
      'provider (cuda12)', () async {
    final r = await _resolver(
      jsonEncode([
        {'type': 'file', 'path': 'cuda12-int4/genai_config.json'},
        {'type': 'file', 'path': 'cuda12-int4/model.onnx'},
      ]),
    ).make.resolve('org/repo', platform: 'linux');
    expect(r.notes.join(' '), contains('may fail to load'));
  });

  test('native: a hyphenated web-gpu folder is the WebGPU one, ahead of '
      'gpu/', () async {
    final r =
        await _resolver(
          jsonEncode([
            for (final folder in ['gpu/gpu-int4', 'web-gpu/int4']) ...[
              {'type': 'file', 'path': '$folder/genai_config.json'},
              {'type': 'file', 'path': '$folder/model.onnx'},
            ],
          ]),
        ).make.resolve(
          'org/repo',
          platform: 'macos',
          preferredBackend: PreferredBackend.gpu,
        );
    expect(r.directoryName, 'org__repo__web-gpu__int4');
  });

  test('native: a GPU folder on a platform without a GPU provider is '
      'flagged, not promised WebGPU', () async {
    final r = await _resolver(
      jsonEncode([
        {'type': 'file', 'path': 'webgpu/genai_config.json'},
        {'type': 'file', 'path': 'webgpu/model.onnx'},
      ]),
    ).make.resolve('org/repo', platform: 'linux');
    expect(r.notes.join(' '), contains('may fail to load'));
    expect(r.notes.join(' '), isNot(contains('to run it on the WebGPU')));
  });

  for (final backend in [null, PreferredBackend.cpu, PreferredBackend.npu]) {
    test('native: ${backend?.name ?? "unset"} on macOS picks the CPU '
        'folder', () async {
      final r = await _resolver(
        epTree,
      ).make.resolve('org/repo', platform: 'macos', preferredBackend: backend);
      expect(r.directoryName, 'org__repo__cpu_and_mobile__cpu-int4');
    });
  }

  test('native: gpu on iOS and Linux picks the CPU folder: no GPU provider '
      'is bundled there', () async {
    for (final platform in ['ios', 'linux']) {
      final r = await _resolver(epTree).make.resolve(
        'org/repo',
        platform: platform,
        preferredBackend: PreferredBackend.gpu,
      );
      expect(
        r.directoryName,
        'org__repo__cpu_and_mobile__cpu-int4',
        reason: platform,
      );
    }
  });

  group('the backend hint (fromHuggingFace preferredBackend)', () {
    test(
      'gpu on macOS: the WebGPU folder, reported as gpu, no hint note',
      () async {
        final r = await _resolver(epTree).make.resolve(
          'org/repo',
          platform: 'macos',
          preferredBackend: PreferredBackend.gpu,
        );
        expect(r.directoryName, 'org__repo__webgpu__webgpu-int4');
        expect(r.runtime.preferredBackend, PreferredBackend.gpu);
        expect(r.notes.join(' '), isNot(contains('was asked')));
      },
    );

    test('no hint: the CPU folder, reported as cpu', () async {
      final r = await _resolver(
        epTree,
      ).make.resolve('org/repo', platform: 'macos');
      expect(r.runtime.preferredBackend, PreferredBackend.cpu);
      expect(r.notes.join(' '), isNot(contains('was asked')));
    });

    test('gpu on Linux cannot be honoured: the CPU folder, reported as cpu, '
        'and a note says why', () async {
      final r = await _resolver(epTree).make.resolve(
        'org/repo',
        platform: 'linux',
        preferredBackend: PreferredBackend.gpu,
      );
      expect(r.directoryName, 'org__repo__cpu_and_mobile__cpu-int4');
      expect(r.runtime.preferredBackend, PreferredBackend.cpu);
      expect(
        r.notes.join(' '),
        allOf(contains('preferredBackend gpu was asked'), contains('linux')),
      );
    });

    test('gpu on macOS with no GPU folder: the CPU folder, reported as cpu, '
        'and a note says the repo has none', () async {
      final r = await _resolver(_tree).make.resolve(
        'org/repo',
        platform: 'macos',
        preferredBackend: PreferredBackend.gpu,
      );
      expect(r.runtime.preferredBackend, PreferredBackend.cpu);
      expect(
        r.notes.join(' '),
        allOf(
          contains('preferredBackend gpu was asked'),
          contains('no WebGPU or generic GPU variant'),
        ),
      );
    });

    test('npu: no NPU provider, so the CPU folder with a note', () async {
      final r = await _resolver(epTree).make.resolve(
        'org/repo',
        platform: 'android',
        preferredBackend: PreferredBackend.npu,
      );
      expect(r.runtime.preferredBackend, PreferredBackend.cpu);
      expect(r.notes.join(' '), contains('preferredBackend npu was asked'));
    });

    test(
      'an unlabeled folder reports no backend: its config decides',
      () async {
        final r = await _resolver(
          jsonEncode([
            {'type': 'file', 'path': 'genai_config.json'},
            {'type': 'file', 'path': 'model.onnx'},
          ]),
        ).make.resolve('org/repo', platform: 'macos');
        expect(r.runtime.preferredBackend, isNull);
        expect(r.notes.join(' '), isNot(contains('CPU execution-provider')));
        expect(r.notes.join(' '), contains('genai_config.json decides'));
      },
    );

    test('web carries a cpu or gpu hint for the Transformers.js arm', () async {
      for (final backend in [PreferredBackend.cpu, PreferredBackend.gpu]) {
        final r = await _resolver(
          '[]',
        ).make.resolve('org/repo', platform: 'web', preferredBackend: backend);
        expect(r.runtime.preferredBackend, backend, reason: backend.name);
      }
      final none = await _resolver(
        '[]',
      ).make.resolve('org/repo', platform: 'web');
      expect(none.runtime.preferredBackend, isNull);
    });

    test('web says an npu hint cannot be honoured', () async {
      final r = await _resolver('[]').make.resolve(
        'org/repo',
        platform: 'web',
        preferredBackend: PreferredBackend.npu,
      );
      expect(r.runtime.preferredBackend, isNull);
      expect(r.notes.join(' '), contains('preferredBackend npu was asked'));
    });

    test('a folder for a provider no build uses reports no backend', () async {
      final r = await _resolver(
        jsonEncode([
          {'type': 'file', 'path': 'cuda/cuda-int4/genai_config.json'},
          {'type': 'file', 'path': 'cuda/cuda-int4/model.onnx'},
        ]),
      ).make.resolve('org/repo', platform: 'macos');
      expect(r.runtime.preferredBackend, isNull);
    });
  });

  test(
    'native: a GPU-only repo (no CPU folder) picks the GPU variant and WARNS '
    'a runtime without that provider may not load it — not a false "CPU variant" note',
    () async {
      final h = _resolver(
        jsonEncode([
          {'type': 'file', 'path': 'cuda/cuda-int4/genai_config.json'},
          {'type': 'file', 'path': 'cuda/cuda-int4/model.onnx'},
          {'type': 'file', 'path': 'cuda/cuda-int4/tokenizer.json'},
        ]),
      );
      final r = await h.make.resolve('org/repo', platform: 'macos');
      expect(r.directoryName, 'org__repo__cuda__cuda-int4');
      expect(
        r.notes.any((n) => n.toLowerCase().contains('may fail to load')),
        isTrue,
        reason: 'a GPU export must be flagged, not silently claimed as CPU',
      );
      expect(
        r.notes.any((n) => n.toLowerCase().contains('cpu execution-provider')),
        isFalse,
      );
    },
  );

  test(
    'native: pinning a GPU variant WARNS a runtime without that provider may not load it',
    () async {
      final h = _resolver(_tree, variant: 'cuda/cuda-int4');
      final r = await h.make.resolve('org/repo', platform: 'macos');
      expect(r.directoryName, 'org__repo__cuda__cuda-int4');
      expect(
        r.notes.any((n) => n.toLowerCase().contains('may fail to load')),
        isTrue,
      );
      expect(
        r.notes.any((n) => n.toLowerCase().contains('cpu execution-provider')),
        isFalse,
      );
    },
  );

  test('native: a file entry with a non-string path is refused (not silently '
      'dropped, which would install an incomplete directory)', () async {
    final h = _resolver(
      jsonEncode([
        {'type': 'file', 'path': 'cpu/genai_config.json'},
        {'type': 'file', 'path': 'cpu/model.onnx'},
        {'type': 'file', 'path': 12345}, // malformed: path is not a string
      ]),
    );
    await expectLater(
      h.make.resolve('org/repo', platform: 'macos'),
      throwsA(isA<StateError>()),
    );
  });

  test(
    'native: >1000 tree entries is refused (undetectable truncation)',
    () async {
      final many = [
        for (var i = 0; i < 1000; i++) {'type': 'file', 'path': 'f$i.bin'},
      ];
      final h = _resolver(jsonEncode(many));
      await expectLater(
        h.make.resolve('org/repo', platform: 'macos'),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('native: a non-array tree response is a clear StateError', () async {
    final h = _resolver(jsonEncode({'error': 'rate limited'}));
    await expectLater(
      h.make.resolve('org/repo', platform: 'macos'),
      throwsA(isA<StateError>()),
    );
  });

  test('native: a folder with genai_config but no .onnx is refused', () async {
    final h = _resolver(
      jsonEncode([
        {'type': 'file', 'path': 'cpu/genai_config.json', 'size': 9},
        {'type': 'file', 'path': 'cpu/tokenizer.json', 'size': 9},
      ]),
    );
    await expectLater(
      h.make.resolve('org/repo', platform: 'macos'),
      throwsA(isA<StateError>()),
    );
  });

  test('native: an explicit variant overrides the backend heuristic', () async {
    final h = _resolver(_tree, variant: 'cuda/cuda-int4');
    final r = await h.make.resolve('org/repo', platform: 'macos');
    expect(r.directoryName, 'org__repo__cuda__cuda-int4');
  });

  test('native: an unknown variant is rejected', () async {
    final h = _resolver(_tree, variant: 'tpu/nope');
    await expectLater(
      h.make.resolve('org/repo', platform: 'macos'),
      throwsArgumentError,
    );
  });

  test('native: a repo without genai_config.json is rejected', () async {
    final h = _resolver(
      jsonEncode([
        {'type': 'file', 'path': 'model.onnx', 'size': 9},
        {'type': 'file', 'path': 'README.md', 'size': 9},
      ]),
    );
    await expectLater(
      h.make.resolve('org/repo', platform: 'macos'),
      throwsA(isA<StateError>()),
    );
  });

  test(
    'native: a root-level ORT-GenAI directory (no EP subfolders) resolves',
    () async {
      final h = _resolver(
        jsonEncode([
          {'type': 'file', 'path': 'genai_config.json', 'size': 9},
          {'type': 'file', 'path': 'model.onnx', 'size': 9},
          {'type': 'file', 'path': 'tokenizer.json', 'size': 9},
        ]),
      );
      final r = await h.make.resolve('org/repo', platform: 'linux');
      expect(r.directoryName, 'org__repo');
      expect(r.files!.map((f) => f.name).toSet(), {
        'genai_config.json',
        'model.onnx',
        'tokenizer.json',
      });
      expect(
        r.url,
        'https://huggingface.co/org/repo/resolve/main/genai_config.json',
      );
    },
  );

  test('web: fileless — files == null and the URL maps to the repo id, '
      'no tree fetch', () async {
    final h = _resolver(_tree);
    final r = await h.make.resolve('org/repo', platform: 'web');
    expect(r.files, isNull);
    expect(r.url, 'https://huggingface.co/org/repo');
    expect(r.fileType, ModelFileType.onnx);
    expect(h.urls, isEmpty, reason: 'web must not hit the tree API');
  });
}
