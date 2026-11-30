// A foreign model record — written by a later release, see
// ModelInfo.isForeignRecord: a JSON object whose string `type` or `source.type`
// this release does not know and whose `id` is its key — survives this
// release: not loaded, not deleted, not rewritten, no install or uninstall
// over it, and cleanupStorage never deletes the files it names. A corrupt
// record (see the `corrupt` group) is still removed, as before.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show releasePendingCopies, refuseForeignRecords;
import 'package:flutter_edge_ai/src/model_management/utils/local_file.dart'
    show debugAppContainerCanMove, debugBundledResourcesAreCopies, fileStamp;
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show MobileModelManager;
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _unknownId = 'future-image.bin';

/// A record as a later release would write it: a type this release lacks,
/// a field this release has never seen, optionally a fromFile source.
Map<String, Object?> _futureRecord({
  String id = _unknownId,
  String? filePath,
}) => {
  'id': id,
  'source': filePath == null
      ? {'type': 'network', 'url': 'https://example.com/$id'}
      : {'type': 'file', 'path': filePath},
  'installedAt': '2026-12-01T10:00:00.000',
  'sizeBytes': 2048,
  'type': 'ModelType.imageGen',
  'hasLoraWeights': false,
  'companions': ['$id.vae'],
};

Future<SharedPreferences> _store(
  Map<String, Map<String, Object?>> records,
) async {
  final prefs = await SharedPreferences.getInstance();
  for (final MapEntry(:key, :value) in records.entries) {
    await prefs.setString('model_$key', jsonEncode(value));
  }
  await prefs.setString('model_index', jsonEncode(records.keys.toList()));
  return prefs;
}

List<String> _index(SharedPreferences prefs) =>
    (jsonDecode(prefs.getString('model_index') ?? '[]') as List).cast<String>();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory documents;
  late Directory support;
  late Directory sources;
  late _RecordingDownloadService downloads;

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('unknown_rec_docs_');
    support = await Directory.systemTemp.createTemp('unknown_rec_sup_');
    sources = await Directory.systemTemp.createTemp('unknown_rec_src_');
    PathProviderPlatform.instance = _FixedPathProvider(
      documents.path,
      support.path,
    );
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    downloads = _RecordingDownloadService();
    await ServiceRegistry.initialize(downloadService: downloads);
  });

  tearDown(() async {
    ServiceRegistry.reset();
    for (final dir in [documents, support, sources]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  repo.ModelRepository repository() => ServiceRegistry.instance.modelRepository;
  Future<String> storage() =>
      ServiceRegistry.instance.fileSystemService.getModelStorageDirectory();

  /// Kept: not loaded or listed, still stored byte for byte and indexed.
  Future<void> expectKept(SharedPreferences prefs, String id) async {
    final before = prefs.getString('model_$id');
    expect(await repository().loadModel(id), isNull, reason: 'not loaded');
    expect(
      (await repository().listInstalled()).map((m) => m.id),
      isNot(contains(id)),
    );
    expect(
      prefs.getString('model_$id'),
      before,
      reason: 'record after load: ${prefs.getString('model_$id')}',
    );
    expect(_index(prefs), contains(id));
    expect(await repository().isUnknownRecord(id), isTrue);
  }

  group('a foreign record', () {
    test('of an unknown type is kept, byte for byte, and indexed', () async {
      final prefs = await _store({_unknownId: _futureRecord()});
      await expectKept(prefs, _unknownId);
      // Not a model of this release: the repository does not count it as
      // installed. The public check still answers that the name is taken.
      expect(await repository().isInstalled(_unknownId), isFalse);
      expect(await FlutterEdgeAi.isModelInstalled(_unknownId), isTrue);
    });

    test('of a known type with an unknown source type is kept', () async {
      final prefs = await _store({
        _unknownId: {
          ..._futureRecord(),
          'type': 'ModelType.inference',
          'source': {'type': 'teleport', 'where': 'elsewhere'},
        },
      });
      await expectKept(prefs, _unknownId);
    });

    test('is not rewritten by a save under its id', () async {
      final prefs = await _store({_unknownId: _futureRecord()});
      final before = prefs.getString('model_$_unknownId');

      await expectLater(
        repository().saveModel(
          repo.ModelInfo(
            id: _unknownId,
            source: ModelSource.network('https://example.com/other.bin'),
            installedAt: DateTime(2026),
            sizeBytes: 1,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
          ),
        ),
        throwsA(isA<StateError>()),
      );
      expect(prefs.getString('model_$_unknownId'), before);
    });

    test('is not deleted by a delete under its id', () async {
      final prefs = await _store({_unknownId: _futureRecord()});
      final before = prefs.getString('model_$_unknownId');

      await repository().deleteModel(_unknownId);

      expect(prefs.getString('model_$_unknownId'), before);
      expect(_index(prefs), contains(_unknownId));
    });

    test('refuses an install of its file name before any byte is '
        'downloaded', () async {
      final prefs = await _store({_unknownId: _futureRecord()});
      final before = prefs.getString('model_$_unknownId');
      final file = File(path.join(await storage(), _unknownId))
        ..writeAsBytesSync([7, 7, 7]);

      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.binary,
        ).fromNetwork('https://example.com/$_unknownId').install(),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(contains(_unknownId), contains('newer version of the app')),
          ),
        ),
      );
      expect(downloads.requestedUrls, isEmpty, reason: 'nothing downloaded');
      expect(file.readAsBytesSync(), [7, 7, 7], reason: 'file untouched');
      expect(prefs.getString('model_$_unknownId'), before);
    });

    test('refuses an uninstall by its id, deleting nothing', () async {
      final prefs = await _store({_unknownId: _futureRecord()});
      final before = prefs.getString('model_$_unknownId');
      final file = File(path.join(await storage(), _unknownId))
        ..writeAsBytesSync([7]);

      await expectLater(
        FlutterEdgeAi.uninstallModel(_unknownId),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            contains('newer version of the app'),
          ),
        ),
      );
      expect(file.existsSync(), isTrue);
      expect(prefs.getString('model_$_unknownId'), before);
    });

    test('leaves a name it only mentions to its owner: uninstalled, then '
        'installed again', () async {
      // Panel on #910: a decision record names the model it was fitted on.
      // Refusing that name would leave the user without the model, for good.
      final prefs = await _store({
        'gemma.bin': {
          'id': 'gemma.bin',
          'source': {'type': 'network', 'url': 'https://example.com/gemma.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'decision.bin': {
          ..._futureRecord(id: 'decision.bin'),
          'baseModel': 'gemma.bin',
        },
      });
      final foreignBefore = prefs.getString('model_decision.bin');
      final model = File(path.join(await storage(), 'gemma.bin'))
        ..writeAsBytesSync([1, 2, 3]);

      await FlutterEdgeAi.uninstallModel('gemma.bin');
      expect(model.existsSync(), isFalse, reason: 'its owner removed it');
      expect(prefs.getString('model_gemma.bin'), isNull);

      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.binary,
      ).fromNetwork('https://example.com/gemma.bin').install();
      expect(downloads.requestedUrls, ['https://example.com/gemma.bin']);
      expect(prefs.getString('model_decision.bin'), foreignBefore);
    });

    test('stops the uninstall of a directory model holding a foreign file, '
        'deleting nothing', () async {
      // Codex on #910: uninstalling the directory model `model` deletes its
      // whole directory, so a foreign `model/future.bin` in it must stop it.
      final prefs = await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'model/future.bin': _futureRecord(id: 'model/future.bin'),
      });
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      final known = File(path.join(dir.path, 'a.onnx'))..writeAsBytesSync([1]);
      final foreign = File(path.join(dir.path, 'future.bin'))
        ..writeAsBytesSync([2]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model'),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('model/future.bin'),
              contains('newer version of the app'),
            ),
          ),
        ),
      );
      expect(foreign.existsSync(), isTrue, reason: 'foreign file deleted');
      expect(known.existsSync(), isTrue, reason: 'nothing deleted');
      expect(prefs.getString('model_model/future.bin'), isNotNull);
      expect(prefs.getString('model_model/a.onnx'), isNotNull);
    });

    test('stops the uninstall of a directory model when another foreign '
        'record names a file inside it by its path', () async {
      // Codex on #910: the foreign record is flat (`future-model.bin`), its
      // companion `model/future.bin` lies inside the known directory model.
      final prefs = await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'future-model.bin': {
          ..._futureRecord(id: 'future-model.bin'),
          'companion': 'model/future.bin',
        },
      });
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      final known = File(path.join(dir.path, 'a.onnx'))..writeAsBytesSync([1]);
      final foreign = File(path.join(dir.path, 'future.bin'))
        ..writeAsBytesSync([2]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model'),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(contains('model/future.bin'), contains('newer version')),
          ),
        ),
      );
      expect(foreign.existsSync(), isTrue, reason: 'foreign file deleted');
      expect(known.existsSync(), isTrue, reason: 'nothing deleted');
      expect(prefs.getString('model_model/a.onnx'), isNotNull);
    });

    test('lets a directory model go when a foreign record mentions only '
        'its own member', () async {
      final prefs = await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'decision.bin': {
          ..._futureRecord(id: 'decision.bin'),
          'baseModel': 'model/a.onnx',
        },
      });
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      File(path.join(dir.path, 'a.onnx')).writeAsBytesSync([1]);

      await FlutterEdgeAi.uninstallModel('model');
      expect(dir.existsSync(), isFalse);
      expect(prefs.getString('model_model/a.onnx'), isNull);
      expect(prefs.getString('model_decision.bin'), isNotNull);
    });

    test('keeps a journaled copy that a foreign record reads', () async {
      // Panel on #910: releasePendingCopies reads its "still read" set from
      // listInstalled, which leaves foreign records out.
      final prefs = await _store({_unknownId: _futureRecord()});
      final copy = File(path.join(await storage(), _unknownId))
        ..writeAsBytesSync([4, 4]);
      final stamp = (await fileStamp(copy.path))!;
      await prefs.setString(
        PreferencesKeys.pendingCopyReleases,
        jsonEncode([
          {
            'name': _unknownId,
            'path': _unknownId,
            'size': stamp.size,
            'modifiedMs': stamp.modifiedMs,
          },
        ]),
      );

      await releasePendingCopies();
      expect(copy.existsSync(), isTrue, reason: 'a foreign record reads it');
    });

    test('counts a known record in protectedFiles even when its file is '
        'missing, as before', () async {
      // Panel on #910: only a foreign record's mere mentions are filtered
      // by existence; the count apps read for known records is unchanged.
      await _store({
        'gone.bin': {
          'id': 'gone.bin',
          'source': {'type': 'network', 'url': 'https://example.com/gone.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
      });
      final stats = await MobileModelManager().getStorageStats();
      expect(stats['protectedFiles'], 1);
    });

    test(
      'refuses the uninstall of a directory only foreign records fill',
      () async {
        // Codex on #910: listInstalled leaves every member out, so there is no
        // directory model of this release, yet the reason is not "not found".
        await _store({
          'model/future.bin': _futureRecord(id: 'model/future.bin'),
        });
        final dir = Directory(path.join(await storage(), 'model'))
          ..createSync();
        final foreign = File(path.join(dir.path, 'future.bin'))
          ..writeAsBytesSync([2]);

        await expectLater(
          FlutterEdgeAi.uninstallModel('model'),
          throwsA(
            isA<ModelStorageException>().having(
              (e) => e.message,
              'message',
              allOf(contains('model/future.bin'), contains('newer version')),
            ),
          ),
        );
        expect(foreign.existsSync(), isTrue);
      },
    );

    test(
      'answers "not found" for a directory a foreign record only mentions',
      () async {
        // Codex on #910: nothing would be deleted, and nothing a newer version
        // installed lies there.
        await _store({
          'decision.bin': {
            ..._futureRecord(id: 'decision.bin'),
            'baseModel': 'model/a.onnx',
          },
        });

        await expectLater(
          FlutterEdgeAi.uninstallModel('model'),
          throwsA(
            isA<Exception>()
                .having((e) => '$e', 'text', contains('Model not found: model'))
                .having((e) => e, 'type', isNot(isA<ModelStorageException>())),
          ),
        );
      },
    );

    test('stops the uninstall of a directory whose member a foreign record '
        'reads as its own file', () async {
      // Codex on #910: a mention of a member is the member's to remove; a
      // foreign record that reads it (its file source) is not.
      final prefs = await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'reader.bin': _futureRecord(id: 'reader.bin', filePath: 'model/a.onnx'),
      });
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      final member = File(path.join(dir.path, 'a.onnx'))..writeAsBytesSync([1]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(member.existsSync(), isTrue);
      expect(prefs.getString('model_model/a.onnx'), isNotNull);
    });

    test(
      'refuses an install over a path an unknown source type holds',
      () async {
        // Codex on #910: a later release's source may read a file under a
        // field of its own; this release cannot tell it from a mention.
        await _store({
          'bookmarked.bin': {
            ..._futureRecord(id: 'bookmarked.bin'),
            'type': 'ModelType.inference',
            'source': {'type': 'bookmark', 'path': 'model/a.onnx'},
          },
        });
        await expectLater(
          refuseForeignRecords([_File('model/a.onnx')]),
          throwsA(isA<ModelStorageException>()),
        );
      },
    );

    test('refuses the uninstall of a known file a foreign record reads as '
        'its own', () async {
      // Panel on #910 (a): the foreign record's file source is gemma.bin.
      final prefs = await _store({
        'gemma.bin': {
          'id': 'gemma.bin',
          'source': {'type': 'network', 'url': 'https://example.com/gemma.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'reader.bin': _futureRecord(id: 'reader.bin', filePath: 'gemma.bin'),
      });
      final model = File(path.join(await storage(), 'gemma.bin'))
        ..writeAsBytesSync([1, 2, 3]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('gemma.bin'),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(contains('gemma.bin'), contains('newer version')),
          ),
        ),
      );
      expect(model.existsSync(), isTrue);
      expect(prefs.getString('model_gemma.bin'), isNotNull);
    });

    test('refuses the uninstall of a directory model whose directory an '
        'unknown source holds', () async {
      // Panel on #910 (b): the directory itself, not a path inside it.
      final prefs = await _store({
        'phi3/a.onnx': {
          'id': 'phi3/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'bundle.bin': {
          ..._futureRecord(id: 'bundle.bin'),
          'type': 'ModelType.inference',
          'source': {'type': 'bundle', 'dir': 'phi3'},
        },
      });
      final dir = Directory(path.join(await storage(), 'phi3'))..createSync();
      final member = File(path.join(dir.path, 'a.onnx'))..writeAsBytesSync([1]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('phi3'),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(contains('phi3'), contains('newer version')),
          ),
        ),
      );
      expect(member.existsSync(), isTrue);
      expect(prefs.getString('model_phi3/a.onnx'), isNotNull);
    });

    test('answers "newer version" for a name only a foreign record owns, '
        'under another id', () async {
      // Panel on #910 (c): not "Model not found".
      await _store({
        'reader.bin': _futureRecord(id: 'reader.bin', filePath: 'gemma.bin'),
      });
      await expectLater(
        FlutterEdgeAi.uninstallModel('gemma.bin'),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(contains('gemma.bin'), contains('newer version')),
          ),
        ),
      );
    });

    test(
      'owns the copy a known bundled source reads where it is a copy',
      () async {
        // Panel on #910: on Android a bundled source reads
        // <storage>/<resourceName>, a read location, not a mention. Codex: on
        // iOS it reads the bundle in place, so it owns nothing in storage.
        await _store({
          'future-bundled.bin': {
            ..._futureRecord(id: 'future-bundled.bin'),
            'source': {'type': 'bundled', 'resourceName': 'res.bin'},
          },
        });
        addTearDown(() => debugBundledResourcesAreCopies = null);

        debugBundledResourcesAreCopies = true;
        await expectLater(
          refuseForeignRecords([_File('res.bin')]),
          throwsA(isA<ModelStorageException>()),
        );

        debugBundledResourcesAreCopies = false;
        await refuseForeignRecords([_File('res.bin')]);
      },
    );

    test('lets a directory model go when a foreign record only mentions the '
        'directory', () async {
      final prefs = await _store({
        'phi3/a.onnx': {
          'id': 'phi3/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'decision.bin': {
          ..._futureRecord(id: 'decision.bin'),
          'baseModel': 'phi3',
        },
      });
      final dir = Directory(path.join(await storage(), 'phi3'))..createSync();
      File(path.join(dir.path, 'a.onnx')).writeAsBytesSync([1]);

      await FlutterEdgeAi.uninstallModel('phi3');
      expect(dir.existsSync(), isFalse);
      expect(prefs.getString('model_decision.bin'), isNotNull);
    });

    test('refuses the uninstall of a namespaced bundled record whose copy a '
        'foreign record owns', () async {
      // Codex on #910: on Android the known record's copy is
      // <storage>/<resourceName>, not a file named after its id.
      addTearDown(() => debugBundledResourcesAreCopies = null);
      debugBundledResourcesAreCopies = true;
      final prefs = await _store({
        'gemma.task_lora_adapter.bin': {
          'id': 'gemma.task_lora_adapter.bin',
          'source': {'type': 'bundled', 'resourceName': 'adapter.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'future-bundled.bin': {
          ..._futureRecord(id: 'future-bundled.bin'),
          'source': {'type': 'bundled', 'resourceName': 'adapter.bin'},
        },
      });
      final copy = File(path.join(await storage(), 'adapter.bin'))
        ..writeAsBytesSync([5]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('gemma.task_lora_adapter.bin'),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('gemma.task_lora_adapter.bin'),
              contains('adapter.bin'),
              contains('newer version'),
            ),
          ),
        ),
      );
      expect(copy.existsSync(), isTrue);
      expect(prefs.getString('model_gemma.task_lora_adapter.bin'), isNotNull);
    });

    test('refuses the uninstall of a desktop model read from the legacy '
        'Documents path a foreign record reads', () async {
      // Codex on #910: the copy is outside the storage root, so the foreign
      // record names it by its absolute path.
      final legacy = File(path.join(documents.path, 'gemma.bin'))
        ..writeAsBytesSync([1, 2, 3]);
      expect(
        path.isWithin(await storage(), legacy.path),
        isFalse,
        reason: 'the premise: storage is not the legacy Documents directory',
      );
      final prefs = await _store({
        'gemma.bin': {
          'id': 'gemma.bin',
          'source': {'type': 'network', 'url': 'https://example.com/gemma.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'reader.bin': _futureRecord(id: 'reader.bin', filePath: legacy.path),
      });

      await expectLater(
        FlutterEdgeAi.uninstallModel('gemma.bin'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(legacy.existsSync(), isTrue);
      expect(prefs.getString('model_gemma.bin'), isNotNull);
    });

    test('refuses the uninstall of a copy a foreign record reads through '
        'another spelling of its path', () async {
      // Codex on #910: a symbolic link (or a moved iOS container) names the
      // same file differently; file identity decides, not the spelling.
      final copy = File(path.join(await storage(), 'gemma.bin'))
        ..writeAsBytesSync([1, 2, 3]);
      final alias = Link(path.join(sources.path, 'alias.bin'))
        ..createSync(copy.path);
      final prefs = await _store({
        'gemma.bin': {
          'id': 'gemma.bin',
          'source': {'type': 'network', 'url': 'https://example.com/gemma.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'reader.bin': _futureRecord(id: 'reader.bin', filePath: alias.path),
      });

      await expectLater(
        FlutterEdgeAi.uninstallModel('gemma.bin'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(copy.existsSync(), isTrue);
      expect(prefs.getString('model_gemma.bin'), isNotNull);
    });

    test('refuses the uninstall of a file a foreign record owns under '
        'another case, on a case-insensitive volume', () async {
      // Panel on #910: APFS (the macOS and iOS default) does not tell
      // Gemma.bin from gemma.bin; path.equals under posix does.
      final copy = File(path.join(await storage(), 'gemma.bin'))
        ..writeAsBytesSync([1, 2, 3]);
      if (!File(path.join(await storage(), 'GEMMA.BIN')).existsSync()) {
        markTestSkipped('the volume is case-sensitive');
        return;
      }
      final prefs = await _store({
        'gemma.bin': {
          'id': 'gemma.bin',
          'source': {'type': 'network', 'url': 'https://example.com/gemma.bin'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'Gemma.bin': _futureRecord(id: 'Gemma.bin'),
      });

      await expectLater(
        FlutterEdgeAi.uninstallModel('gemma.bin'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(copy.existsSync(), isTrue, reason: 'the foreign file deleted');
      expect(prefs.getString('model_gemma.bin'), isNotNull);
    });

    test('refuses an install over a file a foreign record owns under another '
        'case, on a case-insensitive volume', () async {
      File(path.join(await storage(), 'Gemma.bin')).writeAsBytesSync([7]);
      if (!File(path.join(await storage(), 'GEMMA.BIN')).existsSync()) {
        markTestSkipped('the volume is case-sensitive');
        return;
      }
      await _store({'Gemma.bin': _futureRecord(id: 'Gemma.bin')});
      await expectLater(
        refuseForeignRecords([_File('gemma.bin')]),
        throwsA(isA<ModelStorageException>()),
      );
    });

    test('looks the app container up once per uninstall, however many '
        'foreign file sources there are', () async {
      // Panel on #910: on iOS each lookup is a platform-channel round trip.
      addTearDown(() => debugAppContainerCanMove = null);
      debugAppContainerCanMove = true;
      Map<String, Object?> known(String id) => {
        'id': id,
        'source': {'type': 'network', 'url': 'https://example.com/$id'},
        'installedAt': '2026-01-01T00:00:00.000',
        'sizeBytes': 3,
        'type': 'ModelType.inference',
        'hasLoraWeights': false,
      };
      await _store({'a.bin': known('a.bin'), 'b.bin': known('b.bin')});
      for (final name in ['a.bin', 'b.bin']) {
        File(path.join(await storage(), name)).writeAsBytesSync([1]);
      }
      final paths = PathProviderPlatform.instance as _FixedPathProvider;

      var before = paths.documentsLookups;
      await FlutterEdgeAi.uninstallModel('a.bin');
      final withNone = paths.documentsLookups - before;

      final prefs = await SharedPreferences.getInstance();
      final ids = [for (var i = 0; i < 4; i++) 'reader$i.bin'];
      for (final id in ids) {
        await prefs.setString(
          'model_$id',
          jsonEncode(
            _futureRecord(id: id, filePath: path.join(sources.path, id)),
          ),
        );
      }
      await prefs.setString(
        'model_index',
        jsonEncode([..._index(prefs), ...ids]),
      );

      before = paths.documentsLookups;
      await FlutterEdgeAi.uninstallModel('b.bin');
      final withFour = paths.documentsLookups - before;

      expect(withFour - withNone, lessThanOrEqualTo(1));
    });

    test('is no installed model to activate: the spec is not ready, has no '
        'paths, and making it ready is refused', () async {
      // Codex on #910: activation asked the repository whether the file is
      // installed, and a foreign record answered yes.
      await _store({'future.bin': _futureRecord(id: 'future.bin')});
      final file = File(path.join(await storage(), 'future.bin'))
        ..writeAsBytesSync(List.filled(2 * 1024 * 1024, 1));
      final spec = InferenceModelSpec(
        name: 'future',
        modelSource: ModelSource.network('https://example.com/future.bin'),
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.binary,
      );
      final manager = MobileModelManager();

      expect(await manager.isModelInstalled(spec), isFalse);
      expect(await manager.getModelFilePaths(spec), isNull);
      await expectLater(
        manager.ensureModelReadyFromSpec(spec),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            contains('newer version of the app'),
          ),
        ),
      );
      expect(file.lengthSync(), 2 * 1024 * 1024, reason: 'its file untouched');
      expect(downloads.requestedUrls, isEmpty);
    });

    test('stops the uninstall of a directory model holding a foreign file '
        'under another case, on a case-insensitive volume', () async {
      // Codex on #910: MODEL/future.bin is in the directory model's own
      // directory on APFS, but not by the string.
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      if (!Directory(path.join(await storage(), 'MODEL')).existsSync()) {
        markTestSkipped('the volume is case-sensitive');
        return;
      }
      final prefs = await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'MODEL/future.bin': _futureRecord(id: 'MODEL/future.bin'),
      });
      final member = File(path.join(dir.path, 'a.onnx'))..writeAsBytesSync([1]);
      final foreign = File(path.join(dir.path, 'future.bin'))
        ..writeAsBytesSync([2]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(foreign.existsSync(), isTrue);
      expect(member.existsSync(), isTrue);
      expect(prefs.getString('model_model/a.onnx'), isNotNull);
    });

    test('stops the uninstall of a directory model holding a file a foreign '
        'record reads through a linked directory', () async {
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      final link = Link(path.join(sources.path, 'linked'))
        ..createSync(dir.path);
      final prefs = await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'reader.bin': _futureRecord(
          id: 'reader.bin',
          filePath: path.join(link.path, 'future.bin'),
        ),
      });
      File(path.join(dir.path, 'a.onnx')).writeAsBytesSync([1]);
      final foreign = File(path.join(dir.path, 'future.bin'))
        ..writeAsBytesSync([2]);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(foreign.existsSync(), isTrue);
      expect(prefs.getString('model_model/a.onnx'), isNotNull);
    });

    test('reports an unreadable directory of a directory model as a storage '
        'failure', () async {
      // Panel on #910: the identity walk lists the directory; a raw
      // FileSystemException left uninstallModel.
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      File(path.join(dir.path, 'a.onnx')).writeAsBytesSync([1]);
      final locked = Directory(path.join(dir.path, 'locked'))..createSync();
      // POSIX permissions only, and not as root (which reads it anyway).
      if (Platform.isWindows) {
        markTestSkipped('no POSIX directory permissions on Windows');
        return;
      }
      await Process.run('chmod', ['000', locked.path]);
      if (!_unreadable(locked)) {
        await Process.run('chmod', ['755', locked.path]);
        markTestSkipped('the directory stays readable (running as root?)');
        return;
      }
      addTearDown(() => Process.run('chmod', ['755', locked.path]));
      await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
        'decision.bin': _futureRecord(id: 'decision.bin'),
      });

      await expectLater(
        FlutterEdgeAi.uninstallModel('model'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(dir.existsSync(), isTrue);
    });

    test('does not walk a directory model\'s directory when no foreign '
        'record exists', () async {
      // Panel on #910: with no foreign name there is nothing to find.
      final dir = Directory(path.join(await storage(), 'model'))..createSync();
      File(path.join(dir.path, 'a.onnx')).writeAsBytesSync([1]);
      final locked = Directory(path.join(dir.path, 'locked'))..createSync();
      // POSIX permissions only, and not as root (which reads it anyway).
      if (Platform.isWindows) {
        markTestSkipped('no POSIX directory permissions on Windows');
        return;
      }
      await Process.run('chmod', ['000', locked.path]);
      if (!_unreadable(locked)) {
        await Process.run('chmod', ['755', locked.path]);
        markTestSkipped('the directory stays readable (running as root?)');
        return;
      }
      addTearDown(() async {
        if (locked.existsSync()) {
          await Process.run('chmod', ['755', locked.path]);
        }
      });
      await _store({
        'model/a.onnx': {
          'id': 'model/a.onnx',
          'source': {'type': 'network', 'url': 'https://example.com/a.onnx'},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 3,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
      });

      Object? error;
      try {
        await FlutterEdgeAi.uninstallModel('model');
      } on Object catch (e) {
        error = e;
      }
      expect('$error', isNot(contains('to check it holds no file of a newer')));
    });

    test('counts a fromFile model in protectedFiles once', () async {
      // Codex on #910: its id and its source's base name are one name.
      final picked = File(path.join(await storage(), '..', 'picked.bin'))
        ..writeAsBytesSync([1, 2]);
      await _store({
        'picked.bin': {
          'id': 'picked.bin',
          'source': {'type': 'file', 'path': picked.path},
          'installedAt': '2026-01-01T00:00:00.000',
          'sizeBytes': 2,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
        },
      });
      final stats = await MobileModelManager().getStorageStats();
      expect(stats['protectedFiles'], 1);
    });

    test('allows an install whose file shares only its leaf name with a '
        'foreign one in another directory', () async {
      // Codex on #910: ORT-GenAI directories share leaf names.
      await _store({
        'future/genai_config.json': _futureRecord(
          id: 'future/genai_config.json',
        ),
      });

      // Another directory, and a flat file: neither is the foreign one.
      await refuseForeignRecords([
        _File('known/genai_config.json'),
        _File('genai_config.json'),
      ]);
      // The foreign target itself is still refused.
      await expectLater(
        refuseForeignRecords([_File('future/genai_config.json')]),
        throwsA(isA<ModelStorageException>()),
      );
    });

    test(
      'keeps every file it names out of cleanupStorage',
      () async {
        final dir = await storage();
        // The record's own file, a copy named by its fromFile source, and a
        // companion named only in a field this release has never seen.
        final own = File(path.join(dir, _unknownId))..writeAsBytesSync([1]);
        final picked = File(path.join(sources.path, 'picked.bin'))
          ..writeAsBytesSync([2]);
        final pickedCopy = File(path.join(dir, 'picked.bin'))
          ..writeAsBytesSync([2]);
        final companion = File(path.join(dir, 'third-vae.bin'))
          ..writeAsBytesSync([3]);
        await _store({
          _unknownId: _futureRecord(),
          'picked.bin': _futureRecord(id: 'picked.bin', filePath: picked.path),
          'third.bin': {
            ..._futureRecord(id: 'third.bin'),
            'companions': ['third-vae.bin'],
          },
        });

        // The names themselves, each once.
        final names = await repository().listUnknownRecordFileNames();
        expect(
          names.toSet().length,
          names.length,
          reason: 'duplicates: $names',
        );
        expect(
          names,
          containsAll([_unknownId, 'picked.bin', 'third.bin', 'third-vae.bin']),
        );

        final manager = MobileModelManager();
        final orphans = await manager.getOrphanedFiles();
        final deleted = await manager.cleanupStorage();

        expect(orphans.map((o) => o.filename), isEmpty);
        expect(deleted, 0);
        for (final f in [own, pickedCopy, companion]) {
          expect(
            f.existsSync(),
            isTrue,
            reason: '${path.basename(f.path)} deleted',
          );
        }
        // Storage stats count the protected names that are files, each once —
        // not the dates and hosts the records also mention.
        expect((await manager.getStorageStats())['protectedFiles'], 3);
      },
      // A file the keep-set misses is reported orphaned, and the scan then
      // waits on background_downloader, which the test host lacks; cap it.
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('a corrupt record is still removed, as before', () {
    // Corrupt: not JSON, not a JSON object, no string `type`, an `id` that is
    // not its key, or a field of the shared shape (`id`, `source`,
    // `installedAt`, `sizeBytes`, `type`, `hasLoraWeights`) missing or of the
    // wrong type, whatever its type and source type.
    final cases = <String, String>{
      'not JSON': '{not json',
      'not an object': '[1, 2]',
      'type not a string': jsonEncode({
        ..._futureRecord(id: 'broken.bin'),
        'type': 7,
      }),
      'unknown type, but its id is not its key': jsonEncode(
        _futureRecord(id: 'someone-else.bin')..remove('sizeBytes'),
      ),
      // Every record shares the shape this release writes; an unknown type
      // or source type is read only after it holds.
      'unknown type, missing sizeBytes': jsonEncode(
        _futureRecord(id: 'broken.bin')..remove('sizeBytes'),
      ),
      'unknown source type, installedAt not a date': jsonEncode({
        ..._futureRecord(id: 'broken.bin'),
        'type': 'ModelType.inference',
        'source': {'type': 'teleport'},
        'installedAt': 'yesterday',
      }),
      'unknown type, a network source without its url': jsonEncode({
        ..._futureRecord(id: 'broken.bin'),
        'source': {'type': 'network'},
      }),
      'known type and source, missing sizeBytes': jsonEncode(
        {..._futureRecord(id: 'broken.bin'), 'type': 'ModelType.inference'}
          ..remove('sizeBytes'),
      ),
    };
    for (final MapEntry(key: label, value: raw) in cases.entries) {
      test(label, () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('model_broken.bin', raw);
        await prefs.setString('model_index', jsonEncode(['broken.bin']));

        expect(await repository().loadModel('broken.bin'), isNull);
        expect(prefs.getString('model_broken.bin'), isNull);
        expect(_index(prefs), isNot(contains('broken.bin')));
      });
    }
  });
}

final class _RecordingDownloadService implements DownloadService {
  final List<String> requestedUrls = [];

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    requestedUrls.add(url);
    await File(targetPath).writeAsBytes(Uint8List(2 * 1024 * 1024));
  }

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    requestedUrls.add(url);
    await File(targetPath).writeAsBytes(Uint8List(2 * 1024 * 1024));
    yield 100;
  }
}

final class _FixedPathProvider extends PathProviderPlatform {
  _FixedPathProvider(this.documents, this.support);

  final String documents;
  final String support;

  /// How many times the documents directory was asked for: on iOS each
  /// is a platform-channel round trip.
  int documentsLookups = 0;

  @override
  Future<String?> getApplicationDocumentsPath() async {
    documentsLookups++;
    return documents;
  }

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getApplicationCachePath() async => support;

  @override
  Future<String?> getTemporaryPath() async => support;
}

class _File extends ModelFile {
  _File(this.filename);

  @override
  final String filename;

  @override
  ModelSource get source =>
      ModelSource.network('https://example.com/$filename');

  @override
  String get prefsKey => 'test_$filename';

  @override
  bool get isRequired => true;
}

/// Whether listing [directory] fails, as it does once its permissions are
/// taken away from a user who is not root.
bool _unreadable(Directory directory) {
  try {
    directory.listSync();
    return false;
  } on FileSystemException {
    return true;
  }
}
