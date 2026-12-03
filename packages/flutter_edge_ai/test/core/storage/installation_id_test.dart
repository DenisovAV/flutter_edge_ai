// idv1 (design 4.3), frozen at 2.9.0: golden vectors per role and source
// kind. Each id was computed outside Dart (Python's json.dumps with sorted
// keys and hashlib.sha256 over the canonical JSON shown), so a change of the
// canonical form, the key order or the digest turns a vector red.
//
// Run: flutter test test/core/storage/installation_id_test.dart

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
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
          FilelessIdentity? fileless,
          String? customName,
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
          fileless: null,
          customName: null,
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
              '{"family":"gemmaIt","fileType":"task","fileless":null,"files":[{"path":"gemma.task","source":"network:https://huggingface.co:443/g/resolve/main/gemma.task"}],"role":"inference","v":1}',
          id: 'inference:ac6586f7f7988129',
        ),
        (
          name: 'inference, network with LoRA (files sorted by path)',
          role: 'inference',
          family: 'gemmaIt',
          fileType: 'binary',
          fileless: null,
          customName: null,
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
              '{"family":"gemmaIt","fileType":"binary","fileless":null,"files":[{"path":"gemma.bin","source":"network:https://example.com:443/gemma.bin"},{"path":"gemma__lora.bin","source":"network:https://example.com:443/lora.bin"}],"role":"inference","v":1}',
          id: 'inference:0ec30700fdcbd168',
        ),
        (
          name: 'embedding, asset',
          role: 'embedding',
          family: null,
          fileType: null,
          fileless: null,
          customName: null,
          files: [
            IdentityFile('e.tflite', source(AssetSource('models/e.tflite'))),
            IdentityFile(
              'e__tok.model',
              source(AssetSource('/assets/models/tok.model')),
            ),
          ],
          json:
              '{"family":null,"fileType":null,"fileless":null,"files":[{"path":"e.tflite","source":"asset:assets/models/e.tflite"},{"path":"e__tok.model","source":"asset:assets/models/tok.model"}],"role":"embedding","v":1}',
          id: 'embedding:a637441c8fc353bd',
        ),
        (
          name: 'stt, bundled',
          role: 'stt',
          family: 'whisper',
          fileType: null,
          fileless: null,
          customName: null,
          files: [
            IdentityFile('w.tflite', source(BundledSource('w.tflite'))),
            IdentityFile('w__tok.json', source(BundledSource('tok.json'))),
          ],
          json:
              '{"family":"whisper","fileType":null,"fileless":null,"files":[{"path":"w.tflite","source":"bundled:w.tflite"},{"path":"w__tok.json","source":"bundled:tok.json"}],"role":"stt","v":1}',
          id: 'stt:aba536cc46c844e0',
        ),
        (
          name: 'tts, file in the iOS container',
          role: 'tts',
          family: 'matcha',
          fileType: null,
          fileless: null,
          customName: null,
          files: [
            IdentityFile(
              'matcha__config.json',
              source(
                FileSource(
                  '/var/mobile/Containers/Data/Application/'
                  'AAAAAAAA-1111-2222-3333-444444444444/Documents/config.json',
                ),
              ),
            ),
          ],
          json:
              '{"family":"matcha","fileType":null,"fileless":null,"files":[{"path":"matcha__config.json","source":"file:container:Documents/config.json"}],"role":"tts","v":1}',
          id: 'tts:800b29b9a6515780',
        ),
        (
          name: 'inference, file outside a container',
          role: 'inference',
          family: 'general',
          fileType: 'litertlm',
          fileless: null,
          customName: null,
          files: [
            IdentityFile(
              'm.litertlm',
              source(FileSource('/data/user/0/app/files/m.litertlm')),
            ),
          ],
          json:
              '{"family":"general","fileType":"litertlm","fileless":null,"files":[{"path":"m.litertlm","source":"file:abs:/data/user/0/app/files/m.litertlm"}],"role":"inference","v":1}',
          id: 'inference:cb704d4342518b38',
        ),
        (
          name: 'inference, a file name outside ASCII (UTF-8, unescaped)',
          role: 'inference',
          family: 'general',
          fileType: 'litertlm',
          fileless: null,
          customName: null,
          files: [
            IdentityFile('café.task', source(FileSource('/data/café.task'))),
          ],
          json:
              '{"family":"general","fileType":"litertlm","fileless":null,"files":[{"path":"café.task","source":"file:abs:/data/café.task"}],"role":"inference","v":1}',
          id: 'inference:0eb32d51be2b1840',
        ),
        (
          name: 'fileless',
          role: 'inference',
          family: 'general',
          fileType: 'builtIn',
          fileless: const FilelessIdentity(
            kind: 'builtIn',
            carrier: 'gemini-nano',
          ),
          customName: null,
          files: const [],
          json:
              '{"family":"general","fileType":"builtIn","fileless":{"carrier":"gemini-nano","kind":"builtIn"},"files":[],"role":"inference","v":1}',
          id: 'inference:6ad124da9485a97c',
        ),
        (
          name: 'custom keyed by name',
          role: 'custom',
          family: null,
          fileType: null,
          fileless: null,
          customName: 'my-scorer',
          files: [
            IdentityFile(
              's.bin',
              source(NetworkSource('https://h:8443/s.bin')),
            ),
          ],
          json:
              '{"family":null,"fileType":null,"fileless":null,"files":[{"path":"s.bin","source":"network:https://h:8443/s.bin"}],"name":"my-scorer","role":"custom","v":1}',
          id: 'custom:c6b9f81841dbb8bb',
        ),
      ];

  vectors.addAll([
    (
      name: 'inference, ORT-GenAI directory (given out of order)',
      role: 'inference',
      family: 'general',
      fileType: 'onnx',
      fileless: null,
      customName: null,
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
          '{"family":"general","fileType":"onnx","fileless":null,"files":[{"path":"phi/genai_config.json","source":"network:https://h:443/phi/genai_config.json"},{"path":"phi/model.onnx","source":"network:https://h:443/phi/model.onnx"},{"path":"phi/tokenizer.json","source":"network:https://h:443/phi/tokenizer.json"}],"role":"inference","v":1}',
      id: 'inference:2a95c28ff6d9e10f',
    ),
    (
      name: 'tts, a multi-file bundle',
      role: 'tts',
      family: 'matcha',
      fileType: null,
      fileless: null,
      customName: null,
      files: [
        for (final name in ['vocoder.tflite', 'config.json', 'model.tflite'])
          IdentityFile(
            'matcha__$name',
            source(NetworkSource('https://h/matcha/$name')),
          ),
      ],
      json:
          '{"family":"matcha","fileType":null,"fileless":null,"files":[{"path":"matcha__config.json","source":"network:https://h:443/matcha/config.json"},{"path":"matcha__model.tflite","source":"network:https://h:443/matcha/model.tflite"},{"path":"matcha__vocoder.tflite","source":"network:https://h:443/matcha/vocoder.tflite"}],"role":"tts","v":1}',
      id: 'tts:ba21d5d16e88c5a8',
    ),
  ]);

  test('files given in reverse order give the same id', () {
    for (final v in vectors) {
      expect(
        installationIdV1(
          role: v.role,
          family: v.family,
          fileType: v.fileType,
          fileless: v.fileless,
          files: v.files.reversed.toList(),
          name: v.customName,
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
          fileless: v.fileless,
          files: v.files,
          name: v.customName,
        ),
        v.json,
      );
      expect(
        installationIdV1(
          role: v.role,
          family: v.family,
          fileType: v.fileType,
          fileless: v.fileless,
          files: v.files,
          name: v.customName,
        ),
        v.id,
      );
      expect(isInstallationId(v.id), isTrue);
    });
  }

  group('canonical sources', () {
    test('an iOS container move keeps the id', () {
      const tail = '/Documents/models/m.task';
      final before = canonicalSource(
        FileSource(
          '/private/var/mobile/Containers/Data/Application/'
          'AAAAAAAA-1111-2222-3333-444444444444$tail',
        ),
      );
      final after = canonicalSource(
        FileSource(
          '/var/mobile/Containers/Data/Application/'
          'BBBBBBBB-5555-6666-7777-888888888888$tail',
        ),
      );
      expect(before, 'file:container:Documents/models/m.task');
      expect(after, before);
    });

    test('a sandboxed macOS container and a non-sandboxed home', () {
      expect(
        canonicalFilePath(
          '/Users/me/Library/Containers/dev.app/Data/Documents/m.task',
        ),
        'container:Documents/m.task',
      );
      expect(
        canonicalFilePath('/Users/me/Downloads/m.task', macHome: '/Users/me'),
        'container:Downloads/m.task',
      );
      expect(
        canonicalFilePath('/Users/other/m.task', macHome: '/Users/me'),
        'abs:/Users/other/m.task',
      );
    });

    test("Android's two spellings of one directory are one", () {
      expect(
        canonicalFilePath('/data/data/dev.app/files/m.task'),
        canonicalFilePath('/data/user/0/dev.app/files/m.task'),
      );
      expect(
        canonicalFilePath('/sdcard/Download/m.task'),
        'abs:/storage/emulated/0/Download/m.task',
      );
      expect(canonicalFilePath('/sdcard'), 'abs:/storage/emulated/0');
      expect(
        canonicalFilePath('/data/user/10/dev.app/m.task'),
        'abs:/data/user/10/dev.app/m.task',
        reason: 'another user keeps its own path',
      );
    });

    test('App Group paths are absolute', () {
      expect(
        canonicalFilePath(
          '/private/var/mobile/Containers/Shared/AppGroup/'
          'AAAAAAAA-1111-2222-3333-444444444444/m.task',
        ),
        startsWith('abs:'),
      );
    });

    test('NFC and NFD spellings are two ids (documented limit)', () {
      final nfc = canonicalFilePath('/data/café.task');
      final nfd = canonicalFilePath('/data/café.task');
      expect(nfc, isNot(nfd));
    });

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
