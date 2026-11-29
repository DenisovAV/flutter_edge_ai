// EmbeddingModelSpec's invariants (R5 §5.1) and the persisted identity's
// three schemas (§5.4): a .litertlm or .gguf bundle is self-contained, a file
// the backend that loads it reads without one has none, everything else needs a
// tokenizer — on every construction path, identity restore included.

import 'dart:convert';

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_test/flutter_test.dart';

EmbeddingModelSpec _bundle({
  String url = 'https://h/embeddinggemma-2-text-270m.litertlm',
  String? modelFilename,
}) => EmbeddingModelSpec(
  name: 'eg2',
  modelSource: ModelSource.network(url),
  modelFilename: modelFilename,
);

EmbeddingModelSpec _pair({
  String model = 'https://h/embeddinggemma-300m_seq256.tflite',
  String tokenizer = 'https://h/sentencepiece.model',
}) => EmbeddingModelSpec(
  name: 'eg1',
  modelSource: ModelSource.network(model),
  tokenizerSource: ModelSource.network(tokenizer),
);

void main() {
  group('EmbeddingModelSpec invariants', () {
    test('a .litertlm bundle installs alone and is self-contained', () {
      final spec = _bundle();
      expect(spec.isSelfContained, isTrue);
      expect(spec.tokenizerSource, isNull);
      expect(spec.files.map((f) => f.filename), [
        'embeddinggemma-2-text-270m.litertlm',
      ]);
    });

    test('the suffix test is ASCII case-insensitive', () {
      expect(_bundle(url: 'https://h/MODEL.LITERTLM').isSelfContained, isTrue);
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/Model.LiteRtLm'),
          tokenizerSource: ModelSource.network('https://h/t.model'),
        ),
        throwsArgumentError,
      );
    });

    test('an explicit .litertlm filename decides, not the URL', () {
      final spec = _bundle(
        url: 'https://h/resolve/abc/blob',
        modelFilename: 'eg2__rev-abc.litertlm',
      );
      expect(spec.isSelfContained, isTrue);
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/x.litertlm'),
          modelFilename: 'x.tflite',
        ),
        throwsArgumentError,
        reason: 'the resolved name is a .tflite, which needs a tokenizer',
      );
    });

    test('a .litertlm bundle given a tokenizer is refused', () {
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/x.litertlm'),
          tokenizerSource: ModelSource.network('https://h/t.model'),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('carries its own tokenizer'),
          ),
        ),
      );
    });

    for (final filename in ['eg2.gguf', 'EG2.GGUF']) {
      test('$filename installs alone, restores, and refuses a tokenizer', () {
        final spec = _bundle(url: 'https://h/opaque', modelFilename: filename);
        expect(spec.isSelfContained, isTrue);
        expect(spec.files.single.filename, filename);
        final record = ActiveEmbeddingIdentityRecord.fromSpec(spec);
        expect(record.schemaVersion, 2);
        expect(
          ActiveEmbeddingIdentityRecord.tryDecode(record.encode())!.toSpec(),
          spec,
        );
        expect(
          () => EmbeddingModelSpec(
            name: 'gguf',
            modelSource: ModelSource.network('https://h/opaque'),
            modelFilename: filename,
            tokenizerSource: ModelSource.network('https://h/t.model'),
          ),
          throwsArgumentError,
        );
      });
    }

    test('any other model without a tokenizer is refused', () {
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/x.tflite'),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('needs a tokenizer'),
          ),
        ),
      );
    });

    test('a tokenizer filename without a tokenizer source is refused', () {
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/x.litertlm'),
          tokenizerFilename: 't.model',
        ),
        throwsArgumentError,
      );
    });

    test('two-file specs keep the collision check and their file order', () {
      final spec = _pair();
      expect(spec.isSelfContained, isFalse);
      expect(spec.files.map((f) => f.filename), [
        'embeddinggemma-300m_seq256.tflite',
        'embeddinggemma-300m_seq256__sentencepiece.model',
      ]);
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/a.tflite'),
          tokenizerSource: ModelSource.network('https://h/t.model'),
          modelFilename: 'same.bin',
          tokenizerFilename: 'same.bin',
        ),
        throwsArgumentError,
      );
    });

    test('== and hashCode cover a null tokenizer', () {
      expect(_bundle(), _bundle());
      expect(_bundle().hashCode, _bundle().hashCode);
      expect(_bundle(), isNot(_pair()));
    });
  });

  group('ActiveEmbeddingIdentityRecord', () {
    test('a two-file spec is written as schema v1, byte for byte as in 2.1', () {
      final encoded = ActiveEmbeddingIdentityRecord.fromSpec(_pair()).encode();
      // Exactly what core 2.1.x wrote: a downgrade must still read it.
      expect(
        encoded,
        '{"schemaVersion":1,"active":true,"name":"eg1",'
        '"modelSource":${jsonEncode(ModelSource.network('https://h/embeddinggemma-300m_seq256.tflite').encode())},'
        '"tokenizerSource":${jsonEncode(ModelSource.network('https://h/sentencepiece.model').encode())},'
        '"modelFilename":"embeddinggemma-300m_seq256.tflite",'
        '"tokenizerFilename":"embeddinggemma-300m_seq256__sentencepiece.model",'
        '"modelFilenameExplicit":false,"tokenizerFilenameExplicit":false}',
      );
    });

    test(
      'a self-contained spec is written as schema v2, no tokenizer keys',
      () {
        final record = ActiveEmbeddingIdentityRecord.fromSpec(_bundle());
        final json = jsonDecode(record.encode()) as Map<String, dynamic>;
        expect(json, {
          'schemaVersion': 2,
          'active': true,
          'name': 'eg2',
          'modelSource': ModelSource.network(
            'https://h/embeddinggemma-2-text-270m.litertlm',
          ).encode(),
          'modelFilename': 'embeddinggemma-2-text-270m.litertlm',
          'modelFilenameExplicit': false,
        });
        expect(record.isSelfContained, isTrue);
      },
    );

    test('v2 round-trips to the same spec', () {
      for (final spec in [
        _bundle(),
        _bundle(url: 'https://h/blob', modelFilename: 'eg2__rev-1.litertlm'),
      ]) {
        final decoded = ActiveEmbeddingIdentityRecord.tryDecode(
          ActiveEmbeddingIdentityRecord.fromSpec(spec).encode(),
        );
        expect(decoded, isNotNull);
        expect(decoded!.toSpec(), spec);
      }
    });

    test('v1 still round-trips', () {
      final decoded = ActiveEmbeddingIdentityRecord.tryDecode(
        ActiveEmbeddingIdentityRecord.fromSpec(_pair()).encode(),
      );
      expect(decoded!.toSpec(), _pair());
      expect(decoded.isSelfContained, isFalse);
    });

    test('a clear is written as v1, so a downgrade still reads it', () {
      expect(
        const ActiveEmbeddingIdentityRecord.cleared().encode(),
        '{"schemaVersion":1,"active":false}',
      );
    });

    test('a 2.1 reader (schema 1 only) rejects v2 and restores nothing', () {
      // core 2.1.x's guard, verbatim: `value['schemaVersion'] !=
      // currentSchemaVersion` (1) → null.
      bool readBy21(String encoded) {
        final value = jsonDecode(encoded);
        return value is Map<String, dynamic> &&
            value['schemaVersion'] == 1 &&
            value['active'] is bool;
      }

      expect(
        readBy21(ActiveEmbeddingIdentityRecord.fromSpec(_bundle()).encode()),
        isFalse,
      );
      expect(
        readBy21(ActiveEmbeddingIdentityRecord.fromSpec(_pair()).encode()),
        isTrue,
      );
    });

    test('mixed records fail closed', () {
      // v2 naming a model that needs a tokenizer.
      expect(
        ActiveEmbeddingIdentityRecord.tryDecode(
          jsonEncode({
            'schemaVersion': 2,
            'active': true,
            'name': 'x',
            'modelSource': ModelSource.network('https://h/x.tflite').encode(),
            'modelFilename': 'x.tflite',
            'modelFilenameExplicit': false,
          }),
        ),
        isNull,
      );
      // v1 pairing a .litertlm bundle with a tokenizer.
      expect(
        ActiveEmbeddingIdentityRecord.tryDecode(
          jsonEncode({
            'schemaVersion': 1,
            'active': true,
            'name': 'x',
            'modelSource': ModelSource.network('https://h/x.litertlm').encode(),
            'tokenizerSource': ModelSource.network(
              'https://h/t.model',
            ).encode(),
            'modelFilename': 'x.litertlm',
            'tokenizerFilename': 'x__t.model',
            'modelFilenameExplicit': false,
            'tokenizerFilenameExplicit': false,
          }),
        ),
        isNull,
      );
      // An inactive v2 is never written — not even one carrying every field.
      expect(
        ActiveEmbeddingIdentityRecord.tryDecode(
          jsonEncode({
            'schemaVersion': 2,
            'active': false,
            'name': 'x',
            'modelSource': ModelSource.network('https://h/x.litertlm').encode(),
            'modelFilename': 'x.litertlm',
            'modelFilenameExplicit': false,
          }),
        ),
        isNull,
      );
      // A v2 whose filename does not resolve from its source.
      expect(
        ActiveEmbeddingIdentityRecord.tryDecode(
          jsonEncode({
            'schemaVersion': 2,
            'active': true,
            'name': 'x',
            'modelSource': ModelSource.network('https://h/x.litertlm').encode(),
            'modelFilename': 'other.litertlm',
            'modelFilenameExplicit': false,
          }),
        ),
        isNull,
      );
    });

    test('a native restore points a v2 record at the installed file', () {
      final record = ActiveEmbeddingIdentityRecord.tryDecode(
        ActiveEmbeddingIdentityRecord.fromSpec(_bundle()).encode(),
      )!;
      final restored = record.toSpec(
        runtimeModelSource: FileSource(
          '/data/embeddinggemma-2-text-270m.litertlm',
        ),
        runtimeTokenizerSource: FileSource('/ignored'),
      );
      expect(restored.isSelfContained, isTrue);
      expect(restored.files.single.filename, record.modelFilename);
    });
  });

  group('a file the backend reads without a tokenizer file', () {
    EmbeddingModelSpec image({String? modelFilename}) =>
        embeddingSpecWithoutTokenizerFile(
          name: 'mobilenet',
          modelSource: ModelSource.network(
            'https://h/mobilenet_v3_small.tflite',
          ),
          modelFilename: modelFilename,
        );

    test('core\'s internal factory builds one file and no tokenizer', () {
      for (final url in ['https://h/m.tflite', 'https://h/laya_s256.task']) {
        final spec = embeddingSpecWithoutTokenizerFile(
          name: 'm',
          modelSource: ModelSource.network(url),
        );
        expect(spec.isSelfContained, isTrue);
        expect(spec.tokenizerSource, isNull);
        expect(spec.files, hasLength(1));
      }
    });

    test('the factory refuses a container: one way to build each kind', () {
      expect(
        () => embeddingSpecWithoutTokenizerFile(
          name: 'eg2',
          modelSource: ModelSource.network('https://h/eg2.litertlm'),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('container'),
          ),
        ),
      );
    });

    test('the public constructor still refuses it, naming the rule', () {
      expect(
        () => EmbeddingModelSpec(
          name: 'x',
          modelSource: ModelSource.network('https://h/x.tflite'),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('needs a tokenizer'),
          ),
        ),
      );
    });

    test('it equals the same spec built again', () {
      expect(image(), image());
      expect(image().hashCode, image().hashCode);
    });

    test('it is written as schema v3 with the v2 fields', () {
      final record = ActiveEmbeddingIdentityRecord.fromSpec(image());
      final json = jsonDecode(record.encode()) as Map<String, dynamic>;
      expect(json, {
        'schemaVersion': 3,
        'active': true,
        'name': 'mobilenet',
        'modelSource': ModelSource.network(
          'https://h/mobilenet_v3_small.tflite',
        ).encode(),
        'modelFilename': 'mobilenet_v3_small.tflite',
        'modelFilenameExplicit': false,
      });
      expect(record.isSelfContained, isTrue);
      expect(
        ActiveEmbeddingIdentityRecord.fromSpec(_bundle()).schemaVersion,
        2,
        reason: 'a container stays schema 2, which 2.8 reads',
      );
    });

    test('v3 round-trips, a pinned filename included', () {
      for (final spec in [
        image(),
        image(modelFilename: 'mobilenet_v3_small__rev-45a8f42.tflite'),
      ]) {
        final decoded = ActiveEmbeddingIdentityRecord.tryDecode(
          ActiveEmbeddingIdentityRecord.fromSpec(spec).encode(),
        );
        expect(decoded, isNotNull);
        expect(decoded!.toSpec(), spec);
        final restored = decoded.toSpec(
          runtimeModelSource: FileSource('/data/mobilenet_v3_small.tflite'),
        );
        expect(restored.isSelfContained, isTrue);
      }
    });

    test('v2 and v3 never read as each other', () {
      Map<String, Object?> fields(String file) => {
        'active': true,
        'name': 'x',
        'modelSource': ModelSource.network('https://h/$file').encode(),
        'modelFilename': file,
        'modelFilenameExplicit': false,
      };
      // A v3 record naming a container.
      expect(
        ActiveEmbeddingIdentityRecord.decode(
          jsonEncode({'schemaVersion': 3, ...fields('x.litertlm')}),
        ).rejection,
        contains('schema 2'),
      );
      // A v2 record naming a file that is not a container: its own reason,
      // not the constructor's install advice.
      expect(
        ActiveEmbeddingIdentityRecord.decode(
          jsonEncode({'schemaVersion': 2, ...fields('x.tflite')}),
        ).rejection,
        contains('a schema-2 record names a .litertlm or .gguf container'),
      );
      // An inactive v3 is never written.
      expect(
        ActiveEmbeddingIdentityRecord.tryDecode(
          jsonEncode({
            'schemaVersion': 3,
            ...fields('x.tflite'),
            'active': false,
          }),
        ),
        isNull,
      );
    });
  });
}
