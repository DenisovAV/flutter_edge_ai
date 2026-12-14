import 'dart:convert';
import 'dart:io';

import 'package:model_registry/check.dart';
import 'package:model_registry/dart_names.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const _rev = '0123456789abcdef0123456789abcdef01234567';
const _sha1 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _sha2 =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

Map<String, Object?> _artifact(
  String path, {
  String sha = _sha1,
  String? name,
}) => {
  'repo': 'litert-community/example',
  'revision': _rev,
  'path': path,
  'sha256': sha,
  'size': 1024,
  'install_filename': name ?? path.split('/').last,
};

Map<String, Object?> _llm() => {
  'id': 'tiny-llm',
  'kind': 'llm',
  'package': 'flutter_edge_ai_litertlm',
  'display_name': 'Tiny LLM',
  'family': 'tiny',
  'arch_class': 'dense',
  'license': 'apache-2.0',
  'license_url': 'https://www.apache.org/licenses/LICENSE-2.0',
  'model_type': 'gemmaIt',
  'capabilities': {
    'image': false,
    'audio': false,
    'function_calls': true,
    'thinking': false,
  },
  'runtime': {'max_tokens': 1024, 'preferred_backend': 'gpu'},
  'variants': [
    {
      'slug': 'generic',
      'file_type': 'litertlm',
      'target': 'generic',
      'file': _artifact('tiny.litertlm'),
    },
    {
      'slug': 'web',
      'file_type': 'litertlm',
      'web_bundle': true,
      'file': _artifact('tiny-web.litertlm', sha: _sha2),
    },
    {
      'slug': 'npu-sm8750',
      'file_type': 'litertlm',
      'target': {
        'npu': {'vendor': 'qualcomm', 'soc': 'SM8750'},
      },
      'fixed_max_tokens': 1280,
      'runtime': {'preferred_backend': 'npu'},
      'file': _artifact('tiny_sm8750.litertlm', sha: _shaNpu),
    },
    {
      'slug': 'gpu',
      'file_type': 'litertlm',
      'target': {
        'gpu': {'runtime': 'artisan'},
      },
      'file': _artifact('tiny-gpu.litertlm', sha: _shaArtisan),
    },
  ],
};

Map<String, Object?> _embedder() => {
  'id': 'tiny-embedder',
  'kind': 'embedder',
  'package': 'flutter_edge_ai_litertlm',
  'display_name': 'Tiny Embedder',
  'family': 'tiny',
  'arch_class': 'encoder',
  'license': 'apache-2.0',
  'license_url': 'https://www.apache.org/licenses/LICENSE-2.0',
  'modalities': ['text'],
  'variants': [
    {
      'slug': 'seq256',
      'file_type': 'tflite',
      'file': _artifact(
        'emb_256.tflite',
        name: 'emb_256__rev-0123456789ab.tflite',
      ),
      'tokenizer': _artifact(
        'sentencepiece.model',
        sha: 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
        name: 'emb-seq256__sentencepiece__rev-0123456789ab.model',
      ),
      'rag_profile_id': 'tiny-seq256-rev-0123456789ab-v1',
      'dimension': 768,
      'max_input_tokens': 256,
    },
  ],
};

/// An image-only embedder the MediaPipe connector runs: no text tower, so no
/// tokenizer and no token bound.
Map<String, Object?> _imageEmbedder() => {
  'id': 'tiny-image',
  'kind': 'embedder',
  'package': 'flutter_edge_ai_mediapipe',
  'display_name': 'Tiny Image',
  'family': 'tiny',
  'arch_class': 'encoder',
  'license': 'apache-2.0',
  'license_url': 'https://www.apache.org/licenses/LICENSE-2.0',
  'modalities': ['image'],
  'variants': [
    {
      'slug': 'generic',
      'file_type': 'tflite',
      'file': _artifact(
        'tiny_image.tflite',
        sha: _sha2,
        name: 'tiny-image__rev-0123456789ab.tflite',
      ),
      'rag_profile_id': 'tiny-image-rev-0123456789ab-image-l2-v1',
      'image_rag_profile_id': 'tiny-image-rev-0123456789ab-image-l2-v1',
      'dimension': 1024,
    },
  ],
};

Map<String, Object?> _stt() => {
  'id': 'tiny-stt',
  'kind': 'stt',
  'package': 'flutter_edge_ai_speech',
  'display_name': 'Tiny STT',
  'family': 'whisper',
  'arch_class': 'speech-recognition',
  'license': 'mit',
  'license_url': 'https://opensource.org/license/mit',
  'stt_type': 'whisper',
  'variants': [
    {
      'slug': 'f32',
      'file_type': 'tflite',
      'file': _artifact('stt.tflite'),
      'tokenizer': _artifact('tokenizer.json', sha: _sha2),
    },
  ],
};

Map<String, Object?> _tts() => {
  'id': 'tiny-tts',
  'kind': 'tts',
  'package': 'flutter_edge_ai_speech',
  'display_name': 'Tiny TTS',
  'family': 'matcha',
  'arch_class': 'speech-synthesis',
  'license': 'mit',
  'license_url': 'https://opensource.org/license/mit',
  'tts_type': 'matcha',
  'variants': [
    {
      'slug': 'bundle',
      'files': [_artifact('a.tflite'), _artifact('b.json', sha: _sha2)],
    },
  ],
};

const _shaNpu =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
const _shaArtisan =
    'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';

/// What inspect_bundle_test.dart would read from [_llm]'s three files.
Map<String, String> _llmFacts({
  Map<String, Object?> generic = const {'size': 1024, 'npu_target': null},
  Map<String, Object?> npu = const {
    'size': 1024,
    'npu_target': 'Qualcomm/SM8750',
    'kv_cache_length': 1280,
  },
  Map<String, Object?> artisan = const {
    'size': 1024,
    'npu_target': null,
    'sections': [
      {'model_type': 'tf_lite_artisan_text_decoder'},
    ],
  },
}) => {
  'derived/$_sha1.json': jsonEncode(generic),
  'derived/$_sha2.json': jsonEncode({'size': 1024, 'npu_target': null}),
  'derived/$_shaNpu.json': jsonEncode(npu),
  'derived/$_shaArtisan.json': jsonEncode(artisan),
};

/// A registry in a temp dir; [entries] are written as models/<id>.yaml.
Directory _registry(
  List<Map<String, Object?>> entries, {
  Map<String, String> extraFiles = const {},
}) {
  final dir = Directory.systemTemp.createTempSync('model_registry_test');
  addTearDown(() => dir.deleteSync(recursive: true));
  final models = Directory(p.join(dir.path, 'models'))..createSync();
  for (final e in entries) {
    // JSON is YAML, and it keeps the fixture independent of a YAML writer.
    File(
      p.join(models.path, '${e['id']}.yaml'),
    ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(e));
  }
  for (final MapEntry(:key, :value) in extraFiles.entries) {
    File(p.join(dir.path, key))
      ..createSync(recursive: true)
      ..writeAsStringSync(value);
  }
  return dir;
}

List<String> _problems(
  List<Map<String, Object?>> entries, {
  Map<String, String> extraFiles = const {},
}) => [
  for (final problem in checkRegistry(
    _registry(entries, extraFiles: extraFiles),
  ).problems)
    problem.toString(),
];

/// [entry] with [edit] applied to a deep copy.
Map<String, Object?> _with(
  Map<String, Object?> entry,
  void Function(Map<String, Object?> e) edit,
) {
  final copy = jsonDecode(jsonEncode(entry)) as Map<String, Object?>;
  edit(copy);
  return copy;
}

Map<String, Object?> _variant(Map<String, Object?> e, int i) =>
    (e['variants'] as List)[i] as Map<String, Object?>;

void main() {
  test('a valid entry of every kind passes', () {
    expect(
      _problems([_llm(), _embedder(), _stt(), _tts()], extraFiles: _llmFacts()),
      isEmpty,
    );
  });

  group('each rule fails its own fixture', () {
    void fails(
      String name,
      List<Map<String, Object?>> entries,
      String message, {
      Map<String, String> extraFiles = const {},
    }) {
      test(name, () {
        final problems = _problems(entries, extraFiles: extraFiles);
        expect(
          problems,
          contains(contains(message)),
          reason: problems.join('\n'),
        );
      });
    }

    fails(
      'a /resolve/main/ URL',
      [_llm()],
      'a /resolve/main/ URL',
      extraFiles: {
        'notes.md': 'https://huggingface.co/x/y/resolve/main/z.litertlm',
      },
    );
    fails('a revision that is not a commit', [
      _with(
        _llm(),
        (e) => (_variant(e, 0)['file'] as Map)['revision'] = 'main',
      ),
    ], 'is not a 40-hex commit');
    fails(
      'two entries with one id',
      [_llm()],
      'duplicate of models/',
      extraFiles: {'models/tiny-llm-copy.yaml': jsonEncode(_llm())},
    );
    fails(
      'an id that is not its file name',
      [_llm()],
      '"tiny-llm" differs from the file name',
      extraFiles: {'models/tiny-llm-copy.yaml': jsonEncode(_llm())},
    );
    fails('an NPU build without its compiled context', [
      _with(_llm(), (e) => _variant(e, 2).remove('fixed_max_tokens')),
    ], 'an NPU build has a compiled context');
    fails('an NPU build that does not prefer npu', [
      _with(_llm(), (e) => _variant(e, 2).remove('runtime')),
    ], 'an NPU build must prefer npu');
    fails('Cyrillic text', [
      _with(
        _llm(),
        // Built from code points: no Cyrillic in the source itself.
        (e) => e['display_name'] =
            'Tiny ${String.fromCharCodes([0x43c, 0x43e, 0x434, 0x435, 0x43b, 0x44c])}',
      ),
    ], 'Cyrillic text');
    fails('an unknown key', [
      _with(_llm(), (e) => _variant(e, 2)['fixed_max_token'] = 1280),
    ], 'fixed_max_token: unknown key');
    fails('an unknown model type', [
      _with(_llm(), (e) => e['model_type'] = 'gemma'),
    ], '"gemma" is not one of');
    fails('an unknown NPU vendor', [
      _with(
        _llm(),
        (e) => ((_variant(e, 2)['target'] as Map)['npu'] as Map)['vendor'] =
            'apple',
      ),
    ], '"apple" is not one of');
    // `target:` (target.dart): generic, {gpu: {runtime: artisan}} or
    // {npu: {vendor, soc}}, and nothing else says it.
    fails('a variant that writes npu: itself', [
      _with(_llm(), (e) {
        final v = _variant(e, 2);
        v['npu'] = (v.remove('target') as Map)['npu'];
      }),
    ], 'npu: not a variant key; write `target: {npu: {vendor, soc}}`');
    fails('a variant that writes gpu_artisan: itself', [
      _with(_llm(), (e) {
        _variant(e, 3)
          ..remove('target')
          ..['gpu_artisan'] = true;
      }),
    ], 'gpu_artisan: not a variant key');
    fails('a bare target string', [
      _with(_llm(), (e) => _variant(e, 3)['target'] = 'gpu_artisan'),
    ], '"generic", {gpu: {runtime: artisan}} or {npu: {vendor, soc}}');
    fails('a GPU runtime other than artisan', [
      _with(
        _llm(),
        (e) => _variant(e, 3)['target'] = {
          'gpu': {'runtime': 'metal'},
        },
      ),
    ], 'target.gpu: needs exactly `runtime`, one of artisan');
    fails('a GPU_ARTISAN target on a web bundle', [
      _with(
        _llm(),
        (e) => _variant(e, 1)['target'] = {
          'gpu': {'runtime': 'artisan'},
        },
      ),
    ], 'a web bundle runs on @litert-lm/core, never on GPU_ARTISAN');
    fails('a GPU_ARTISAN target on a file that is not .litertlm', [
      _with(_llm(), (e) => _variant(e, 3)['file_type'] = 'task'),
    ], 'GPU_ARTISAN loads a .litertlm bundle only');
    fails('a GPU_ARTISAN target that prefers the CPU', [
      _with(
        _llm(),
        (e) => _variant(e, 3)['runtime'] = {'preferred_backend': 'cpu'},
      ),
    ], 'a GPU_ARTISAN build runs on the GPU only; it prefers cpu');
    fails('a GPU_ARTISAN target on an embedder', [
      _with(
        _embedder(),
        (e) => _variant(e, 0)['target'] = {
          'gpu': {'runtime': 'artisan'},
        },
      ),
    ], 'target: only an LLM build has a GPU runtime target');
    fails('an NPU target on a TTS model', [
      _with(
        _tts(),
        (e) => _variant(e, 0)['target'] = {
          'npu': {'vendor': 'qualcomm', 'soc': 'SM8750'},
        },
      ),
    ], 'target: a tts build has no NPU target');
    fails(
      'a GPU_ARTISAN file without the target',
      [_with(_llm(), (e) => _variant(e, 3).remove('target'))],
      'the text model is a tf_lite_artisan_text_decoder; declare '
          '`target: {gpu: {runtime: artisan}}`',
      extraFiles: _llmFacts(),
    );
    fails(
      'a GPU_ARTISAN target on a file without the artisan decoder',
      [_llm()],
      'declared GPU_ARTISAN, but the file has no tf_lite_artisan_text_decoder',
      extraFiles: _llmFacts(artisan: const {'size': 1024, 'npu_target': null}),
    );
    fails('a generic build that prefers npu', [
      _with(
        _llm(),
        (e) => _variant(e, 0)['runtime'] = {'preferred_backend': 'npu'},
      ),
    ], 'npu without an npu target');
    fails('a duplicate slug', [
      _with(_llm(), (e) => _variant(e, 1)['slug'] = 'generic'),
    ], 'duplicate "generic"');
    fails('a withheld variant without an issue', [
      _with(_llm(), (e) => _variant(e, 0)['withhold'] = {'reason': 'crashes'}),
    ], 'withhold.issue: required');
    fails('one install name for two different files', [
      _llm(),
      _with(_llm(), (e) {
        e['id'] = 'other-llm';
        (_variant(e, 0)['file'] as Map)['sha256'] = _sha2;
      }),
    ], 'install_filename "tiny.litertlm" is also');
    fails('an image embedder without an image profile', [
      _with(_embedder(), (e) => e['modalities'] = ['text', 'image']),
    ], 'image_rag_profile_id: required');
    fails('a .tflite embedder without its tokenizer', [
      _with(_embedder(), (e) => _variant(e, 0).remove('tokenizer')),
    ], 'needs its tokenizer');
    test('an image-only embedder needs no tokenizer and no token bound', () {
      final problems = _problems([_imageEmbedder()]);
      expect(
        problems.where((x) => x.contains('tiny-image')),
        isEmpty,
        reason: problems.join('\n'),
      );
    });
    fails('an image-only embedder with a token bound', [
      _with(_imageEmbedder(), (e) => _variant(e, 0)['max_input_tokens'] = 64),
    ], 'the model embeds no text');
    fails('an image-only embedder with a tokenizer', [
      _with(
        _imageEmbedder(),
        (e) => _variant(e, 0)['tokenizer'] = _artifact(
          'sentencepiece.model',
          sha:
              'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
          name: 'tiny-image__sentencepiece.model',
        ),
      ),
    ], 'the model embeds no text');
    fails('an audio-only embedder', [
      _with(_imageEmbedder(), (e) => e['modalities'] = ['audio']),
    ], 'must include text or image');
    fails('an image-only embedder in the LiteRT-LM package', [
      _with(
        _imageEmbedder(),
        (e) => e['package'] = 'flutter_edge_ai_litertlm',
      ),
    ], 'must include text');
    fails('a speech model in the wrong package', [
      _with(_stt(), (e) => e['package'] = 'flutter_edge_ai_litertlm'),
    ], 'is not one of flutter_edge_ai_speech');
    fails(
      'a frozen field changed after it was published',
      [
        _with(
          _embedder(),
          (e) => _variant(e, 0)['rag_profile_id'] = 'tiny-seq256-v2',
        ),
      ],
      'frozen since this release',
      extraFiles: {
        'published/flutter_edge_ai_litertlm/1.16.0.json': jsonEncode({
          'variants': {
            'tiny-embedder/seq256': frozenValues(_variant(_embedder(), 0)),
          },
        }),
      },
    );
    for (final (field, value) in [
      ('sha256', 'f' * 64),
      ('install_filename', 'tiny-seq256__other.model'),
    ]) {
      fails(
        'a tokenizer $field changed after it was published, same profile id',
        [
          _with(
            _embedder(),
            (e) => (_variant(e, 0)['tokenizer'] as Map)[field] = value,
          ),
        ],
        'tokenizer_$field: frozen since this release',
        extraFiles: {
          'published/flutter_edge_ai_litertlm/1.16.0.json': jsonEncode({
            'variants': {
              'tiny-embedder/seq256': frozenValues(_variant(_embedder(), 0)),
            },
          }),
        },
      );
    }
    fails(
      'an LLM install name with another extension',
      [
        _with(
          _llm(),
          (e) => (_variant(e, 0)['file'] as Map)['install_filename'] = 'x.task',
        ),
      ],
      'an LLM keeps its file\'s extension',
      extraFiles: _llmFacts(),
    );
    fails('an STT tokenizer install name that is not its file name', [
      _with(
        _stt(),
        (e) => (_variant(e, 0)['tokenizer'] as Map)['install_filename'] =
            'other.json',
      ),
    ], 'core installs an STT model under its URL\'s file name');
    fails(
      'a slug whose Dart getter is a reserved word',
      [_with(_llm(), (e) => _variant(e, 1)['slug'] = 'default')],
      '"default" is a Dart reserved word',
      extraFiles: _llmFacts(),
    );
    fails(
      'a slug whose Dart getter shadows a CatalogModel member',
      [_with(_llm(), (e) => _variant(e, 1)['slug'] = 'variants')],
      '"variants" is taken',
      extraFiles: _llmFacts(),
    );
    fails('two models with one Dart getter', [
      _with(_llm(), (e) => e['id'] = 'tiny-2-5'),
      _with(_llm(), (e) {
        e['id'] = 'tiny-2.5';
        for (final v in e['variants'] as List) {
          final file = (v as Map)['file'] as Map;
          file['install_filename'] = 'b_${file['install_filename']}';
        }
      }),
    ], '"tiny2_5" is taken');
    fails('a .litertlm file never read', [
      _llm(),
    ], 'no facts read from its bytes');
    fails(
      'an NPU target the bytes contradict',
      [_llm()],
      'declared Qualcomm/SM8750, but the file is compiled for Qualcomm/SM8650',
      extraFiles: _llmFacts(
        npu: {
          'size': 1024,
          'npu_target': 'Qualcomm/SM8650',
          'kv_cache_length': 1280,
        },
      ),
    );
    fails(
      'a compiled file declared generic',
      [_llm()],
      'the file is compiled for Google/Tensor_G5; declare that npu target',
      extraFiles: _llmFacts(
        generic: {'size': 1024, 'npu_target': 'Google/Tensor_G5'},
      ),
    );
    fails(
      'a compiled context the bytes contradict',
      [_llm()],
      'the decode graph is built for a 4096-token cache',
      extraFiles: _llmFacts(
        npu: {
          'size': 1024,
          'npu_target': 'Qualcomm/SM8750',
          'kv_cache_length': 4096,
        },
      ),
    );
    fails(
      'a runtime context above the compiled one',
      [
        _with(_llm(), (e) {
          _variant(e, 2)['runtime'] = {
            'max_tokens': 2048,
            'preferred_backend': 'npu',
          };
        }),
      ],
      '2048 is more than the compiled 1280',
      extraFiles: _llmFacts(),
    );
    fails(
      'a native file that is not a LiteRT-LM container',
      [_llm()],
      'its bytes are not a LiteRT-LM container (notLitertlm)',
      extraFiles: _llmFacts(generic: {'size': 1024, 'problem': 'notLitertlm'}),
    );
    fails(
      'facts no registry file references',
      [_llm()],
      'no registry file has this sha256',
      extraFiles: {
        ..._llmFacts(),
        'derived/${'e' * 64}.json': jsonEncode({'size': 1}),
      },
    );
    fails(
      'a published variant deleted',
      [_llm()],
      'published variant is gone',
      extraFiles: {
        'published/flutter_edge_ai_litertlm/1.16.0.json': jsonEncode({
          'variants': {
            'tiny-embedder/seq256': frozenValues(_variant(_embedder(), 0)),
          },
        }),
      },
    );
  });

  // TTS design B (2026-12-06): a published bundle may gain files, instead of
  // a new variant, together with a release that requires the core whose
  // fromCatalog installs a variant's own files.
  group('a published bundle that gained files', () {
    List<String> problemsWith(
      Map<String, Object?> entry, {
      String? coreConstraint,
      Map<String, Object?>? snapshot,
    }) {
      final root = Directory.systemTemp.createTempSync('registry_root');
      addTearDown(() => root.deleteSync(recursive: true));
      final registry = _registry(
        [entry],
        extraFiles: {
          'published/flutter_edge_ai_speech/0.7.2.json': jsonEncode({
            'variants': {
              'tiny-tts/bundle': snapshot ?? frozenValues(_variant(_tts(), 0)),
            },
          }),
        },
      );
      final moved = registry.renameSync(p.join(root.path, 'model_registry'));
      addTearDown(() => moved.renameSync(registry.path));
      final package = p.join(root.path, 'packages', 'flutter_edge_ai_speech');
      File(p.join(package, 'CHANGELOG.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '## Unreleased\n- More files.\n\n'
          '## 0.7.2\n- Model catalog: `LiteRtSpeechModels`.\n',
        );
      if (coreConstraint != null) {
        File(p.join(package, 'pubspec.yaml')).writeAsStringSync(
          'name: flutter_edge_ai_speech\n'
          'dependencies:\n'
          '  flutter_edge_ai: $coreConstraint\n',
        );
      }
      return [
        for (final x in checkRegistry(Directory(moved.path)).problems) '$x',
      ];
    }

    final grown = _with(_tts(), (e) {
      (_variant(e, 0)['files'] as List).add(
        _artifact('c_static.tflite', sha: _shaNpu),
      );
    });

    test('passes when the package requires flutter_edge_ai >=2.9.0', () {
      for (final constraint in [
        '^2.9.0',
        "'>=2.9.0 <3.0.0'",
        '^2.10.1',
        // A pre-release of the first core with design B.
        '^2.9.0-dev.3',
        "'>=2.9.0-0 <3.0.0'",
      ]) {
        expect(
          problemsWith(grown, coreConstraint: constraint),
          isEmpty,
          reason: constraint,
        );
      }
    });

    test('fails while the package allows an older flutter_edge_ai, or names '
        'none', () {
      for (final constraint in ['^2.8.0', "'>=2.8.5 <3.0.0'", 'any', null]) {
        expect(
          problemsWith(grown, coreConstraint: constraint),
          contains(
            allOf(
              contains('gained c_static.tflite after this release'),
              contains('requires flutter_edge_ai >=2.9.0'),
            ),
          ),
          reason: '$constraint',
        );
      }
    });

    test('the problem says why the floor is not read', () {
      for (final (constraint, why) in [
        ('^2.8.0', 'it requires >=2.8.0'),
        ('any', 'it allows any flutter_edge_ai (any)'),
        ('not-a-version', 'its pubspec does not read'),
        (null, 'packages/flutter_edge_ai_speech/pubspec.yaml is missing'),
      ]) {
        expect(
          problemsWith(grown, coreConstraint: constraint),
          contains(contains(why)),
          reason: '$constraint',
        );
      }
    });

    test('an old file moved to another url is a frozen field, once the '
        'snapshot records urls', () {
      final moved = _with(grown, (e) {
        ((_variant(e, 0)['files'] as List)[0] as Map)['revision'] = 'f' * 40;
      });
      expect(
        problemsWith(moved, coreConstraint: '^2.9.0'),
        contains(contains('.url: frozen since this release')),
      );
      // A snapshot written before urls were frozen holds none to keep.
      expect(
        problemsWith(
          moved,
          coreConstraint: '^2.9.0',
          snapshot: frozenValues(_variant(_tts(), 0))..remove('url'),
        ),
        isEmpty,
      );
    });

    test('a file that went, or changed, is still a frozen field', () {
      for (final (what, entry) in [
        (
          'a file went',
          _with(_tts(), (e) {
            final files = _variant(e, 0)['files'] as List;
            files
              ..removeAt(1)
              ..add(_artifact('c_static.tflite', sha: _shaNpu))
              ..add(_artifact('d_static.tflite', sha: _shaArtisan));
          }),
        ),
        (
          'a file changed',
          _with(grown, (e) {
            ((_variant(e, 0)['files'] as List)[0] as Map)['sha256'] = 'e' * 64;
          }),
        ),
        (
          'a file listed again',
          _with(_tts(), (e) {
            final files = _variant(e, 0)['files'] as List;
            files.add(files.first);
          }),
        ),
        (
          'a file listed again under another case',
          _with(_tts(), (e) {
            final files = _variant(e, 0)['files'] as List;
            files.add({...files.first as Map, 'install_filename': 'A.tflite'});
          }),
        ),
        (
          'only the order changed',
          _with(_tts(), (e) {
            final files = _variant(e, 0)['files'] as List;
            files.add(files.removeAt(0));
          }),
        ),
      ]) {
        expect(
          problemsWith(entry, coreConstraint: '^2.9.0'),
          contains(contains('frozen since this release')),
          reason: what,
        );
      }
    });
  });

  group('a released catalog has its published snapshots', () {
    List<String> problemsWith(String changelog, Map<String, String> files) {
      final root = Directory.systemTemp.createTempSync('registry_root');
      addTearDown(() => root.deleteSync(recursive: true));
      final registry = _registry(
        [_llm()],
        extraFiles: {..._llmFacts(), ...files},
      );
      final moved = registry.renameSync(p.join(root.path, 'model_registry'));
      // Back where _registry's own tear-down deletes it, before root goes.
      addTearDown(() => moved.renameSync(registry.path));
      File(
          p.join(
            root.path,
            'packages',
            'flutter_edge_ai_litertlm',
            'CHANGELOG.md',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(changelog);
      return [
        for (final x in checkRegistry(Directory(moved.path)).problems) '$x',
      ];
    }

    const changelog = """## Unreleased
- Model catalog: more models.

## 1.21.0
- Something else.

## 1.20.0
- Model catalog: `LiteRtLmModels`.

## 1.19.0
- Before the catalog.
""";

    test('a reworded bullet still counts once a snapshot is frozen', () {
      const reworded = '''## 1.21.0
- Catalog of pinned builds.

## 1.20.0
- `LiteRtLmModels`, pinned builds.
''';
      final problems = problemsWith(reworded, {
        'published/flutter_edge_ai_litertlm/1.20.0.json': jsonEncode({
          'variants': {
            for (final v in (_llm()['variants']! as List).indexed)
              'tiny-llm/${(v.$2 as Map)['slug']}': frozenValues(
                _variant(_llm(), v.$1),
              ),
          },
        }),
      });
      expect(problems, contains(contains('1.21.0 released its catalog')));
    });

    test('a release heading in another form is a problem', () {
      expect(
        problemsWith('## 1.20.0 (2026-11-01)\n- Model catalog.\n', const {}),
        contains(contains('names a version but is not')),
      );
    });

    test('only a heading that starts with a version names one', () {
      final problems = problemsWith(
        '## Migrating from 1.x to 2.0.0\n- text.\n\n'
        '# 1.21.0\n- Model catalog.\n',
        const {},
      );
      expect(problems.where((x) => x.contains('names a version but is not')), [
        contains('"# 1.21.0"'),
      ]);
    });

    test('a ### subheading or a fenced # line stays in the release', () {
      const sections = '''## 1.20.0
### Added
```sh
# not a heading
```
- Model catalog: `LiteRtLmModels`.
''';
      expect(
        problemsWith(sections, const {}),
        contains(contains('1.20.0 released its catalog')),
      );
    });

    test('a ~~~ fence is a fence; one that never closes is a problem', () {
      const tilde = '''## 1.20.0
~~~sh
# not a heading
~~~
- Model catalog: `LiteRtLmModels`.
''';
      expect(
        problemsWith(tilde, const {}),
        contains(contains('1.20.0 released its catalog')),
      );
      expect(
        problemsWith('## 1.20.0\n```\n# x\n- Model catalog.\n', const {}),
        contains(contains('a ``` block that never closes')),
      );
    });

    test('fences as CommonMark reads them', () {
      // "```dart" inside an open block does not close it; a four-backtick
      // fence closes on four, not three; a line indented four spaces is not
      // a fence. The marker after each block is still read.
      for (final (what, text) in [
        (
          '```dart inside',
          '## 1.20.0\n```\n```dart\n# x\n```\n- Model catalog.\n',
        ),
        (
          'four backticks',
          '## 1.20.0\n````\n```\n# x\n````\n- Model catalog.\n',
        ),
        ('indented four', '## 1.20.0\n    ```\n- Model catalog.\n'),
        // ``` inside a ~~~ block does not close it.
        (
          'other character',
          '## 1.20.0\n~~~\n```\n# x\n~~~\n- Model catalog.\n',
        ),
        // A backtick in the info string: not a fence at all.
        ('backtick info', '## 1.20.0\n``` a`b\n- Model catalog.\n'),
        // A closer may be longer, and carry trailing spaces.
        ('longer closer', '## 1.20.0\n```\n# x\n`````\n- Model catalog.\n'),
        ('trailing spaces', '## 1.20.0\n```\n# x\n```   \n- Model catalog.\n'),
        // Indented one to three spaces is still a fence.
        (
          'indented three',
          '## 1.20.0\n   ```\n# x\n   ```\n- Model catalog.\n',
        ),
      ]) {
        final problems = problemsWith(text, const {});
        expect(
          problems,
          contains(contains('1.20.0 released its catalog')),
          reason: what,
        );
        expect(
          problems.where((x) => x.contains('never closes')),
          isEmpty,
          reason: what,
        );
      }
    });

    test('a snapshot of a version the CHANGELOG does not name', () {
      expect(
        problemsWith(changelog, {
          'published/flutter_edge_ai_litertlm/1.30.0.json': jsonEncode({
            'variants': <String, Object?>{},
          }),
        }),
        contains(contains('has no "## 1.30.0" for')),
      );
    });

    test('a missing CHANGELOG is a problem', () {
      final root = Directory.systemTemp.createTempSync('registry_root');
      addTearDown(() => root.deleteSync(recursive: true));
      final registry = _registry([_llm()], extraFiles: _llmFacts());
      final moved = registry.renameSync(p.join(root.path, 'model_registry'));
      addTearDown(() => moved.renameSync(registry.path));
      Directory(p.join(root.path, 'packages')).createSync();
      expect([
        for (final x in checkRegistry(Directory(moved.path)).problems) '$x',
      ], contains(contains('CHANGELOG.md: -: missing')));
    });

    test('a repository without its packages is a problem', () {
      final root = Directory.systemTemp.createTempSync('registry_root');
      addTearDown(() => root.deleteSync(recursive: true));
      final registry = _registry([_llm()], extraFiles: _llmFacts());
      final moved = registry.renameSync(p.join(root.path, 'model_registry'));
      addTearDown(() => moved.renameSync(registry.path));
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      expect([
        for (final x in checkRegistry(Directory(moved.path)).problems) '$x',
      ], contains(contains('missing beside model_registry')));
    });

    test('the release in progress: its missing snapshot stops check only, '
        'and only for the version the pubspec names', () {
      final problems = problemsWith(changelog, const {});
      // problemsWith returns text; rebuild the Problem the check makes.
      expect(problems, contains(contains('1.20.0 released its catalog')));
      final missing = Problem(
        'published/flutter_edge_ai_litertlm/1.20.0.json',
        '-',
        'missing',
        awaitsFreeze: ('flutter_edge_ai_litertlm', '1.20.0'),
      );
      final other = Problem('models/x.yaml', '-', 'broken');
      const releasing = {'flutter_edge_ai_litertlm': '1.20.0'};
      for (final command in [
        'freeze',
        'generate',
        'evidence',
        'release-check',
      ]) {
        final gate = releaseGate(
          command,
          [missing, other],
          releasing,
          package: 'flutter_edge_ai_litertlm',
        );
        expect(gate.blocking, [other], reason: command);
        expect(gate.pending, [missing], reason: command);
      }
      expect(releaseGate('check', [missing], releasing).blocking, [missing]);
      // release-check of a package lets only its own snapshot pass.
      expect(
        releaseGate(
          'release-check',
          [missing],
          releasing,
          package: 'flutter_edge_ai_speech',
        ).blocking,
        [missing],
      );
      expect(
        releaseGate(
          'release-check',
          [missing],
          releasing,
          package: 'flutter_edge_ai_litertlm',
        ).pending,
        [missing],
      );
      // Two packages released together freeze in either order: freeze lets
      // the other's pending snapshot pass too.
      final speechMissing = Problem(
        'published/flutter_edge_ai_speech/0.5.13.json',
        '-',
        'missing',
        awaitsFreeze: ('flutter_edge_ai_speech', '0.5.13'),
      );
      const both = {
        'flutter_edge_ai_litertlm': '1.20.0',
        'flutter_edge_ai_speech': '0.5.13',
      };
      for (final package in both.keys) {
        expect(
          releaseGate(
            'freeze',
            [missing, speechMissing],
            both,
            package: package,
          ).blocking,
          isEmpty,
          reason: package,
        );
      }
      // A snapshot git once held is a shipped one deleted: it stops freeze.
      expect(
        releaseGate(
          'freeze',
          [missing],
          releasing,
          package: 'flutter_edge_ai_litertlm',
          everCommitted: (file) => file == missing.file,
        ).blocking,
        [missing],
      );
      // An older version's snapshot is no release in progress.
      expect(
        releaseGate(
          'freeze',
          [missing],
          {'flutter_edge_ai_litertlm': '1.21.0'},
        ).blocking,
        [missing],
      );
    });

    test('the check marks the missing snapshot it reports', () {
      final root = Directory.systemTemp.createTempSync('registry_root');
      addTearDown(() => root.deleteSync(recursive: true));
      final registry = _registry([_llm()], extraFiles: _llmFacts());
      final moved = registry.renameSync(p.join(root.path, 'model_registry'));
      addTearDown(() => moved.renameSync(registry.path));
      File(
          p.join(
            root.path,
            'packages',
            'flutter_edge_ai_litertlm',
            'CHANGELOG.md',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('## 1.20.0\n- Model catalog.\n');
      final marked = [
        for (final x in checkRegistry(Directory(moved.path)).problems)
          if (x.awaitsFreeze != null) x.awaitsFreeze,
      ];
      expect(marked, [('flutter_edge_ai_litertlm', '1.20.0')]);
    });

    test('a lower-case marker counts', () {
      expect(
        problemsWith('## 1.20.0\n- model catalog: pinned.\n', const {}),
        contains(contains('1.20.0 released its catalog')),
      );
    });

    test('every version from the first catalog release on', () {
      expect(
        problemsWith(changelog, const {}),
        containsAll([
          contains('flutter_edge_ai_litertlm 1.21.0 released its catalog'),
          contains('flutter_edge_ai_litertlm 1.20.0 released its catalog'),
        ]),
      );
      final none = problemsWith(changelog, {
        for (final v in ['1.20.0', '1.21.0'])
          'published/flutter_edge_ai_litertlm/$v.json': jsonEncode({
            'variants': {
              for (final v in (_llm()['variants']! as List).indexed)
                'tiny-llm/${(v.$2 as Map)['slug']}': frozenValues(
                  _variant(_llm(), v.$1),
                ),
            },
          }),
      });
      expect(none.where((x) => x.contains('released its catalog')), isEmpty);
      expect(none.where((x) => x.contains('1.19.0')), isEmpty);
    });
  });

  test('two files whose install names differ only by case collide', () {
    expect(
      _problems([
        _with(_llm(), (e) {
          (_variant(e, 1)['file']! as Map)['install_filename'] =
              'Tiny.litertlm';
        }),
      ], extraFiles: _llmFacts()),
      contains(contains('is also')),
    );
  });

  test('an install name every platform takes', () {
    for (final bad in [
      'CON.litertlm',
      'a:b.task',
      'x.',
      'a?.bin',
      'dir/x.bin',
      // A published bundle joins its file names with commas.
      'voice,en.tflite',
    ]) {
      expect(isPortableFileName(bad), isFalse, reason: bad);
    }
    expect(isPortableFileName('gemma-4-E2B-it.litertlm'), isTrue);
    expect(
      _problems([
        _with(_llm(), (e) {
          (_variant(e, 0)['file']! as Map)['install_filename'] = 'NUL.litertlm';
        }),
      ], extraFiles: _llmFacts()),
      contains(contains('every platform takes')),
    );
  });

  test('Dart names keep numbers apart', () {
    expect(dartMemberName('gemma-4-e2b-it'), 'gemma4E2bIt');
    expect(dartMemberName('qwen3-0.6b'), 'qwen3_0_6b');
    expect(dartMemberName('qwen2.5-1.5b-instruct'), 'qwen2_5_1_5bInstruct');
    expect(dartMemberName('npu-tensor-g6'), 'npuTensorG6');
    expect(dartClassName('LiteRtLm', 'gemma-4-e2b-it'), 'LiteRtLmGemma4E2bIt');
  });

  test('the repo registry passes', () {
    final registry = Directory(
      p.normalize(p.join('..', '..', 'model_registry')),
    );
    final result = checkRegistry(registry);
    expect(result.problems.map((x) => '$x'), isEmpty);
    expect(result.entries, isNotEmpty);
  });

  test('every repo entry is plain YAML the generator can read', () {
    final models = Directory(
      p.normalize(p.join('..', '..', 'model_registry', 'models')),
    );
    for (final file in models.listSync().whereType<File>()) {
      expect(
        loadYaml(file.readAsStringSync()),
        isA<YamlMap>(),
        reason: file.path,
      );
    }
  });
}
