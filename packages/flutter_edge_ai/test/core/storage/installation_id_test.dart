// idv1 (design 4.3), frozen at 2.9.0: golden vectors per role and source
// kind. Each id was computed outside Dart (Python's json.dumps with sorted
// keys and hashlib.sha256 over the canonical JSON shown), so a change of the
// canonical form, the key order or the digest turns a vector red.
//
// Run: flutter test test/core/storage/installation_id_test.dart
// (in a browser through test/web/storage_formats_web_test.dart)

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';

void main() {
  String source(ModelSource s) => canonicalSource(s);

  final vectors =
      <
        ({
          String name,
          String role,
          String? family,
          String? fileType,
          List<IdentityFile> files,
          String json,
          String id,
        })
      >[
        (
          name: 'inference, network',
          role: 'inference',
          family: 'gemmaIt',
          fileType: 'task',
          files: [
            IdentityFile(
              'gemma.task',
              source(
                NetworkSource(
                  'https://HuggingFace.co/g/resolve/main/gemma.task?download=true',
                  authToken: 'hf_secret',
                ),
              ),
            ),
          ],
          json:
              '{"family":"gemmaIt","fileType":"task","files":[{"path":"gemma.task","source":"network:https://huggingface.co:443/g/resolve/main/gemma.task"}],"role":"inference","v":1}',
          id: 'inference:7b5006f8c85e90d6',
        ),
        (
          name: 'inference, network with LoRA (files sorted by path)',
          role: 'inference',
          family: 'gemmaIt',
          fileType: 'binary',
          files: [
            IdentityFile(
              'gemma__lora.bin',
              source(NetworkSource('https://example.com/lora.bin')),
            ),
            IdentityFile(
              'gemma.bin',
              source(NetworkSource('https://example.com:443/gemma.bin')),
            ),
          ],
          json:
              '{"family":"gemmaIt","fileType":"binary","files":[{"path":"gemma.bin","source":"network:https://example.com:443/gemma.bin"},{"path":"gemma__lora.bin","source":"network:https://example.com:443/lora.bin"}],"role":"inference","v":1}',
          id: 'inference:90804d6e0fda7ddf',
        ),
        (
          name: 'embedding, asset',
          role: 'embedding',
          family: null,
          fileType: null,
          files: [
            IdentityFile('e.tflite', source(AssetSource('models/e.tflite'))),
            IdentityFile(
              'e__tok.model',
              source(AssetSource('/assets/models/tok.model')),
            ),
          ],
          json:
              '{"family":null,"fileType":null,"files":[{"path":"e.tflite","source":"asset:assets/models/e.tflite"},{"path":"e__tok.model","source":"asset:assets/models/tok.model"}],"role":"embedding","v":1}',
          id: 'embedding:6dc6e8038eed66cd',
        ),
        (
          name: 'stt, bundled',
          role: 'stt',
          family: 'whisper',
          fileType: null,
          files: [
            IdentityFile('w.tflite', source(BundledSource('w.tflite'))),
            IdentityFile('w__tok.json', source(BundledSource('tok.json'))),
          ],
          json:
              '{"family":"whisper","fileType":null,"files":[{"path":"w.tflite","source":"bundled:w.tflite"},{"path":"w__tok.json","source":"bundled:tok.json"}],"role":"stt","v":1}',
          id: 'stt:bdb22b86022358a5',
        ),
        (
          name: 'inference, a file name outside ASCII (UTF-8, unescaped)',
          role: 'inference',
          family: 'general',
          fileType: 'litertlm',
          files: [
            IdentityFile('café.task', source(AssetSource('models/café.task'))),
          ],
          json:
              '{"family":"general","fileType":"litertlm","files":[{"path":"café.task","source":"asset:assets/models/café.task"}],"role":"inference","v":1}',
          id: 'inference:f45ba67e1e4b6f4b',
        ),
      ];

  vectors.addAll([
    (
      name: 'inference, ORT-GenAI directory (given out of order)',
      role: 'inference',
      family: 'general',
      fileType: 'onnx',
      files: [
        IdentityFile(
          'phi/tokenizer.json',
          source(NetworkSource('https://h/phi/tokenizer.json')),
        ),
        IdentityFile(
          'phi/genai_config.json',
          source(NetworkSource('https://h/phi/genai_config.json')),
        ),
        IdentityFile(
          'phi/model.onnx',
          source(NetworkSource('https://h/phi/model.onnx')),
        ),
      ],
      json:
          '{"family":"general","fileType":"onnx","files":[{"path":"phi/genai_config.json","source":"network:https://h:443/phi/genai_config.json"},{"path":"phi/model.onnx","source":"network:https://h:443/phi/model.onnx"},{"path":"phi/tokenizer.json","source":"network:https://h:443/phi/tokenizer.json"}],"role":"inference","v":1}',
      id: 'inference:3d767d2cc7bab341',
    ),
    (
      name: 'tts, a multi-file bundle',
      role: 'tts',
      family: 'matcha',
      fileType: null,
      files: [
        for (final name in ['vocoder.tflite', 'config.json', 'model.tflite'])
          IdentityFile(
            'matcha__$name',
            source(NetworkSource('https://h/matcha/$name')),
          ),
      ],
      json:
          '{"family":"matcha","fileType":null,"files":[{"path":"matcha__config.json","source":"network:https://h:443/matcha/config.json"},{"path":"matcha__model.tflite","source":"network:https://h:443/matcha/model.tflite"},{"path":"matcha__vocoder.tflite","source":"network:https://h:443/matcha/vocoder.tflite"}],"role":"tts","v":1}',
      id: 'tts:ee48bf4fe2795607',
    ),
  ]);

  test('files given in reverse order give the same id', () {
    for (final v in vectors) {
      expect(
        installationIdV1(
          role: v.role,
          family: v.family,
          fileType: v.fileType,
          files: v.files.reversed.toList(),
        ),
        v.id,
        reason: v.name,
      );
    }
  });

  for (final v in vectors) {
    test('golden: ${v.name}', () {
      expect(
        idv1Json(
          role: v.role,
          family: v.family,
          fileType: v.fileType,
          files: v.files,
        ),
        v.json,
      );
      expect(
        installationIdV1(
          role: v.role,
          family: v.family,
          fileType: v.fileType,
          files: v.files,
        ),
        v.id,
      );
      expect(isInstallationId(v.id), isTrue);
    });
  }

  group('canonical sources', () {
    test('a fromFile source has no idv1 form in PR 1: refused (PR 2c adds it; '
        'FileSource is native only)', () {
      expect(
        () => canonicalSource(FileSource('/data/user/0/dev.app/m.task')),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            'fromFile installations are not supported by install storage v2 '
                'yet',
          ),
        ),
      );
    }, testOn: 'vm');

    test('network: scheme and host in lower case, the port always written, '
        'no query, fragment, user info or token', () {
      expect(
        canonicalSource(
          NetworkSource(
            'HTTP://user:pw@Example.COM/a/b.bin?x=1#f',
            authToken: 't',
          ),
        ),
        'network:http://example.com:80/a/b.bin',
      );
    });
  });

  test('item 64: a role outside the id shape and two files at one path are '
      'refused', () {
    for (final role in ['Inference', 'emb-edding', '', 'stt2', 'a:b']) {
      expect(
        () => installationIdV1(role: role, files: const []),
        throwsArgumentError,
        reason: role,
      );
    }
    expect(
      () => installationIdV1(
        role: 'inference',
        files: const [
          IdentityFile('m.task', 'network:https://h:443/a'),
          IdentityFile('m.task', 'network:https://h:443/b'),
        ],
      ),
      throwsArgumentError,
    );
  });

  test('item 64: an IPv6 host keeps its brackets', () {
    expect(
      canonicalSource(NetworkSource('http://[::1]:8080/m.task')),
      'network:http://[::1]:8080/m.task',
    );
    expect(
      canonicalSource(NetworkSource('https://[2001:DB8::1]/m.task')),
      'network:https://[2001:db8::1]:443/m.task',
    );
  });

  test('golden: a fileless installation (PR 5, a built-in OS model): '
      'files [] and the fileless key, present only when set', () {
    const fileless = FilelessIdentity(kind: 'builtIn', carrier: 'gemini-nano');
    expect(
      idv1Json(
        role: 'inference',
        family: 'general',
        fileType: 'builtIn',
        files: const [],
        fileless: fileless,
      ),
      '{"family":"general","fileType":"builtIn","fileless":{"carrier":"gemini-nano","kind":"builtIn"},"files":[],"role":"inference","v":1}',
    );
    expect(
      installationIdV1(
        role: 'inference',
        family: 'general',
        fileType: 'builtIn',
        files: const [],
        fileless: fileless,
      ),
      'inference:6ad124da9485a97c',
    );
    expect(
      () => installationIdV1(
        role: 'inference',
        files: [IdentityFile('m.task', 'bundled:m.task')],
        fileless: fileless,
      ),
      throwsArgumentError,
      reason: 'a fileless installation has no file',
    );
  });

  test('golden: a legacy entry of a fromFile model (PR 6, option A): idv1 over '
      'one file, its source spelled file:<path as recorded>', () {
    expect(
      legacyInstallationId(
        role: 'embedding',
        name: 'e.tflite',
        source: ModelSource.file('/data/user/0/app/e.tflite'),
      ),
      'embedding:8c86cd7c207aa8c0',
    );
  }, skip: kIsWeb ? 'no fromFile source on the web' : null);

  test('a legacy entry of any other source: idv1 over one file', () {
    final network = NetworkSource('https://example.com/gemma.task');
    expect(
      legacyInstallationId(
        role: 'inference',
        name: 'gemma.task',
        source: network,
      ),
      installationIdV1(
        role: 'inference',
        files: [IdentityFile('gemma.task', canonicalSource(network))],
      ),
    );
  });

  test('canonicalJson sorts keys at every level', () {
    expect(
      canonicalJson({
        'b': 1,
        'a': {
          'd': 2,
          'c': [
            {'z': 1, 'y': 2},
          ],
        },
      }),
      '{"a":{"c":[{"y":2,"z":1}],"d":2},"b":1}',
    );
  });
}
