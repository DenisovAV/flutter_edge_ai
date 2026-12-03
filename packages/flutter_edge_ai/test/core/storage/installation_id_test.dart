// idv1 (design 4.3), frozen at 2.9.0: golden vectors per role and source
// kind. Each id was computed outside Dart (Python's json.dumps with sorted
// keys and hashlib.sha256 over the canonical JSON shown), so a change of the
// canonical form, the key order or the digest turns a vector red.
//
// Run: flutter test test/core/storage/installation_id_test.dart
// (in a browser through test/web/storage_formats_web_test.dart)

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String source(ModelSource s) => canonicalSource(s);
  // The canonical form of a FileSource, which the web refuses to build:
  // these vectors run in the browser too.
  String file(String path, {String? containerRoot}) =>
      'file:${canonicalFilePath(path, containerRoot: containerRoot)}';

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
          name: 'tts, file in the iOS container',
          role: 'tts',
          family: 'matcha',
          fileType: null,
          files: [
            IdentityFile(
              'matcha__config.json',
              file(
                '/var/mobile/Containers/Data/Application/'
                'AAAAAAAA-1111-2222-3333-444444444444/Documents/config.json',
                containerRoot:
                    '/var/mobile/Containers/Data/Application/'
                    'AAAAAAAA-1111-2222-3333-444444444444',
              ),
            ),
          ],
          json:
              '{"family":"matcha","fileType":null,"files":[{"path":"matcha__config.json","source":"file:container:Documents/config.json"}],"role":"tts","v":1}',
          id: 'tts:ccb427b4d0985614',
        ),
        (
          name: 'inference, an App Group file spelled under /private/var',
          role: 'inference',
          family: 'general',
          fileType: 'task',
          files: [
            IdentityFile(
              'm.task',
              file(
                '/private/var/mobile/Containers/Shared/AppGroup/'
                'AAAAAAAA-1111-2222-3333-444444444444/m.task',
              ),
            ),
          ],
          json:
              '{"family":"general","fileType":"task","files":[{"path":"m.task","source":"file:abs:/var/mobile/Containers/Shared/AppGroup/AAAAAAAA-1111-2222-3333-444444444444/m.task"}],"role":"inference","v":1}',
          id: 'inference:e601de071e92aa5d',
        ),
        (
          name: 'tts, the same file spelled under /private/var',
          role: 'tts',
          family: 'matcha',
          fileType: null,
          files: [
            IdentityFile(
              'matcha__config.json',
              file(
                '/private/var/mobile/Containers/Data/Application/'
                'AAAAAAAA-1111-2222-3333-444444444444/Documents/config.json',
                containerRoot:
                    '/var/mobile/Containers/Data/Application/'
                    'AAAAAAAA-1111-2222-3333-444444444444',
              ),
            ),
          ],
          json:
              '{"family":"matcha","fileType":null,"files":[{"path":"matcha__config.json","source":"file:container:Documents/config.json"}],"role":"tts","v":1}',
          id: 'tts:ccb427b4d0985614',
        ),
        (
          name: 'inference, file outside a container',
          role: 'inference',
          family: 'general',
          fileType: 'litertlm',
          files: [
            IdentityFile(
              'm.litertlm',
              file('/data/user/0/app/files/m.litertlm'),
            ),
          ],
          json:
              '{"family":"general","fileType":"litertlm","files":[{"path":"m.litertlm","source":"file:abs:/data/user/0/app/files/m.litertlm"}],"role":"inference","v":1}',
          id: 'inference:0585cfa27e9ff4ab',
        ),
        (
          name: 'inference, a file name outside ASCII (UTF-8, unescaped)',
          role: 'inference',
          family: 'general',
          fileType: 'litertlm',
          files: [IdentityFile('café.task', file('/data/café.task'))],
          json:
              '{"family":"general","fileType":"litertlm","files":[{"path":"café.task","source":"file:abs:/data/café.task"}],"role":"inference","v":1}',
          id: 'inference:781f900314ad1d6f',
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
    const own =
        '/var/mobile/Containers/Data/Application/'
        'AAAAAAAA-1111-2222-3333-444444444444';
    const tail = '/Documents/models/m.task';

    test('an iOS container move keeps the id: the caller passes the root it '
        'has this run', () {
      const moved =
          '/var/mobile/Containers/Data/Application/'
          'BBBBBBBB-5555-6666-7777-888888888888';
      final before = file('$own$tail', containerRoot: own);
      final after = file('$moved$tail', containerRoot: moved);
      expect(before, 'file:container:Documents/models/m.task');
      expect(after, before);
    });

    test('a FileSource is file: and canonicalFilePath (FileSource is native '
        'only)', () {
      expect(
        canonicalSource(FileSource('$own$tail'), containerRoot: own),
        file('$own$tail', containerRoot: own),
      );
    }, testOn: 'vm');

    test('item 67: /private/var and /var are one iOS container, in the path '
        'and in the root; a root of / (or empty) is refused', () {
      final ids = {
        for (final (p, root) in [
          ('$own$tail', own),
          ('/private$own$tail', own),
          ('$own$tail', '/private$own'),
          ('/private$own$tail', '/private$own'),
        ])
          canonicalFilePath(p, containerRoot: root),
      };
      expect(ids, {'container:Documents/models/m.task'});
      // Outside any root too (item 71).
      expect(
        canonicalFilePath('/private$own$tail'),
        canonicalFilePath('$own$tail'),
      );
      // Only /private before /var/: macOS's /private/tmp is not /tmp here.
      expect(
        canonicalFilePath('/private/tmp/m.task', containerRoot: '/tmp'),
        'abs:/private/tmp/m.task',
      );
      for (final root in ['/', '']) {
        expect(
          () => canonicalFilePath('/var/m.task', containerRoot: root),
          throwsArgumentError,
          reason: root,
        );
      }
    });

    test('only the own container is container:; another app\'s container, '
        'a backup copy with the iOS shape and a home all differ (item 57)', () {
      final ids = {
        canonicalFilePath('$own$tail', containerRoot: own),
        canonicalFilePath(
          '/var/mobile/Containers/Data/Application/'
          'BBBBBBBB-5555-6666-7777-888888888888$tail',
          containerRoot: own,
        ),
        canonicalFilePath(
          '/Volumes/Backup/Containers/Data/Application/'
          'CCCCCCCC-1111-2222-3333-444444444444$tail',
          containerRoot: own,
        ),
      };
      expect(ids, hasLength(3), reason: '$ids');
      // A non-sandboxed macOS app's home, and a sandbox container under it.
      expect(
        canonicalFilePath('/Users/me$tail', containerRoot: '/Users/me'),
        isNot(
          canonicalFilePath(
            '/Users/me/Library/Containers/dev.app/Data$tail',
            containerRoot: '/Users/me',
          ),
        ),
      );
      expect(
        canonicalFilePath(
          '/var/mobile/Containers/Data/Application/'
          'BBBBBBBB-5555-6666-7777-888888888888$tail',
          containerRoot: own,
        ),
        startsWith('abs:'),
      );
      expect(
        canonicalFilePath('/Users/other/m.task', containerRoot: '/Users/me'),
        'abs:/Users/other/m.task',
      );
      expect(
        canonicalFilePath('/Users/meow/m.task', containerRoot: '/Users/me'),
        'abs:/Users/meow/m.task',
        reason: 'a sibling that shares the root as a prefix',
      );
      expect(canonicalFilePath('$own$tail'), startsWith('abs:'));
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
