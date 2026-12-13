// B89: uninstallEmbedder / uninstallStt / uninstallTts and the model that
// getActiveEmbedder / getActiveStt / getActiveTts built from those files.
//
// Each uninstall closes that model before its files go, as uninstallModel
// closes the inference model (B88): the app's handle stops working, the
// shell forgets it, and a reinstall gets a new one. Before the fix the model
// stayed open and cached, answered from files that were gone, and came back
// from getActive* after a reinstall.
//
// Both shells: the VM default is FlutterEdgeAiMobile; FlutterEdgeAiDesktop is
// what macOS, Linux and Windows apps get, and it caches STT/TTS differently.
//
// Run: flutter test test/core/api/uninstall_loaded_embedder_speech_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../support/v2_test_root.dart' show installedV2Path;

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/src/lifecycle/core_closer.dart'
    show debugCoreCloseLimit;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/model_management/lease_of_spec.dart'
    show acquireLeaseOf;
import 'package:flutter_edge_ai/src/model_management/model_leases.dart'
    show ModelLeases;
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/embedding/embedding_pass.dart';
import 'package:flutter_edge_ai/src/lifecycle/slot_model_cache.dart'
    show attachSlotModelCaches, sttRemovalOf, ttsRemovalOf;
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/model_management/utils/local_file_io.dart'
    show debugBundledResourcesAreCopies;
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/registry/stt_registry.dart';
import 'package:flutter_edge_ai/src/registry/tts_registry.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/engine.dart'
    show
        DecisionModelProvider,
        ImageGeneratorProvider,
        DecisionSession,
        MultiModelEngine,
        DecisionSessionRequest,
        InstallationFiles,
        TtsModelTypeManifest;

import '../../catalog/catalog_fixtures.dart' as fixtures;

import 'package:path/path.dart' as p;

// Clears FileSourceHandler's size floors: 1 MB for model files, 1 KB for
// json and the like.
final _fixtureBytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory documents;
  late Directory appSupport;
  late FlutterEdgeAiPlugin previousPlugin;

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('fg_b89_docs_');
    appSupport = await Directory.systemTemp.createTemp('fg_b89_supp_');
    PathProviderPlatform.instance = _FixedPathProviderPlatform(
      documentsPath: documents.path,
      appSupportPath: appSupport.path,
    );
    SharedPreferences.setMockInitialValues({});
    previousPlugin = FlutterEdgeAiPlugin.instance;
    _resetRegistries();
    await ServiceRegistry.initialize(
      downloadService: _FixtureDownloadService(_fixtureBytes),
    );
  });

  tearDown(() async {
    FlutterEdgeAiPlugin.instance = previousPlugin;
    _resetRegistries();
    for (final dir in [documents, appSupport]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  /// New services whose installs take the 2.8 path, for a test of what
  /// that path still does: a copy two 2.8 records share, a later release's
  /// record, one file two roles' records name. An install storage v2
  /// installation has a directory of its own, which no other reads.
  Future<void> useServicesOn28() async {
    _resetRegistries();
    ServiceRegistry.debugInstallStorageV2 = false;
    addTearDown(() => ServiceRegistry.debugInstallStorageV2 = true);
    await ServiceRegistry.initialize(
      downloadService: _FixtureDownloadService(_fixtureBytes),
    );
  }

  /// Where [name]'s file is while it is installed (its record's location).
  Future<String> installedPath(String name) =>
      ModelFileSystemManager.getModelFilePath(name);

  for (final shell in _Shell.values) {
    group('${shell.name} shell', () {
      setUp(shell.install);

      // #910: after a downgrade the active model's file
      // has a later release's record; loading it says so, not "not found".
      for (final (role, install, register, load, active) in [
        (
          'embedder',
          _installEmbedder,
          () =>
              EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]),
          () => FlutterEdgeAi.getActiveEmbedder(),
          () => FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel,
        ),
        (
          'STT model',
          _installStt,
          () => SttRegistry.instance.registerAll([_FakeSttBackend()]),
          () => FlutterEdgeAi.getActiveStt(),
          () => FlutterEdgeAiPlugin.instance.modelManager.activeSttModel,
        ),
        (
          'TTS model',
          _installTts,
          () => TtsRegistry.instance.registerAll([_FakeTtsBackend()]),
          () => FlutterEdgeAi.getActiveTts(),
          () => FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel,
        ),
      ]) {
        test('the active $role whose file a later release recorded is '
            'refused as a newer version\'s', () async {
          await useServicesOn28();
          register();
          await install();
          final file = active()!.files.first.filename;
          await _recordAsLaterRelease(file);

          await expectLater(
            load(),
            throwsA(
              isA<ModelStorageException>().having(
                (e) => e.message,
                'message',
                allOf(contains(file), contains('newer version of the app')),
              ),
            ),
          );
        });
      }

      test('uninstallEmbedder closes the embedder getActiveEmbedder built '
          'from its files', () async {
        final backend = _FakeEmbeddingBackend();
        EmbeddingRegistry.instance.registerAll([backend]);
        await _installEmbedder();
        final model = await FlutterEdgeAi.getActiveEmbedder();
        expect(
          await model.embed(
            EmbeddingInput.text('a'),
            taskType: TaskType.retrievalQuery,
          ),
          [1.0, 0.0, 0.0],
        );

        await FlutterEdgeAi.uninstallEmbedder();

        expect(model.isClosed, isTrue);
        expect(FlutterEdgeAiPlugin.instance.initializedEmbeddingModel, isNull);
        await expectLater(
          model.embed(
            EmbeddingInput.text('a'),
            taskType: TaskType.retrievalQuery,
          ),
          throwsA(isA<EmbedderClosedException>()),
        );
        await expectLater(
          FlutterEdgeAi.getActiveEmbedder(),
          throwsA(isA<NoActiveModelError>()),
        );

        // Installed again, it is a new embedder.
        await _installEmbedder();
        final again = await FlutterEdgeAi.getActiveEmbedder();
        expect(again, isNot(same(model)));
        expect(backend.describeCalls, 2);
        await again.close();
      });

      test('a decider on the uninstalled embedder fails with '
          'NoActiveModelError, and takes the reinstalled one', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        await _installEmbedder();
        final model = await FlutterEdgeAi.getActiveEmbedder();
        final decider = await model.createDecider(
          options: [
            DeciderOption('a', examples: [EmbeddingInput.text('a1')]),
            DeciderOption('b', examples: [EmbeddingInput.text('b1')]),
          ],
          calibration: const EmbeddingDeciderCalibration.none(),
        );
        final input = DeciderInput(EmbeddingInput.text('about a'));
        expect((await decider.choose(input)).choice, 'a');

        await FlutterEdgeAi.uninstallEmbedder();

        // The closed embedder's request never ran; core's replacement is
        // the active embedder, and there is none.
        await expectLater(
          decider.choose(input),
          throwsA(isA<NoActiveModelError>()),
        );
        expect(decider.isClosed, isFalse);

        await _installEmbedder();
        expect((await decider.choose(input)).choice, 'a');
        await decider.close();
        await FlutterEdgeAiPlugin.instance.initializedEmbeddingModel?.close();
      });

      test('uninstallStt closes the recognizer getActiveStt built from its '
          'files', () async {
        final backend = _FakeSttBackend();
        SttRegistry.instance.registerAll([backend]);
        await _installStt();
        final recognizer = await FlutterEdgeAi.getActiveStt();
        final first = backend.built.single;

        await FlutterEdgeAi.uninstallStt();

        expect(first.closeCalls, 1, reason: 'closed by the uninstall');
        await expectLater(
          FlutterEdgeAi.getActiveStt(),
          throwsA(isA<StateError>()),
        );

        await _installStt();
        final again = await FlutterEdgeAi.getActiveStt();
        expect(again, isNot(same(recognizer)));
        await again.close();
      });

      test('uninstallTts closes the synthesizer getActiveTts built from its '
          'files', () async {
        final backend = _FakeTtsBackend();
        TtsRegistry.instance.registerAll([backend]);
        await _installTts();
        final synthesizer = await FlutterEdgeAi.getActiveTts();
        final first = backend.built.single;

        await FlutterEdgeAi.uninstallTts();

        expect(first.closeCalls, 1, reason: 'closed by the uninstall');
        await expectLater(
          FlutterEdgeAi.getActiveTts(),
          throwsA(isA<StateError>()),
        );

        // Installed again, it is a new synthesizer, not the cached one.
        await _installTts();
        final again = await FlutterEdgeAi.getActiveTts();
        expect(again, isNot(same(synthesizer)));
        expect(backend.built.length, 2);
        await again.close();
      });

      // uninstallModel takes any file's record. One the active embedder,
      // STT or TTS model reads is refused: deleting it would leave that
      // model live on a file that is gone, and uninstallModel clears only
      // the inference identity.
      for (final role in _Role.values) {
        test('uninstallModel refuses a file the active ${role.name} model '
            'reads', () async {
          await role.register();
          await role.install();
          final live = await role.getActive();
          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          final spec = role.active(manager)!;
          expect(spec.files.length, greaterThan(1));
          // The main file, and a second one (a tokenizer, a bundle file).
          for (final file in [spec.files[0].filename, spec.files[1].filename]) {
            final repository = ServiceRegistry.instance.modelRepository;
            final path = await installedPath(file);
            expect(File(path).existsSync(), isTrue, reason: 'installed');

            await expectLater(
              FlutterEdgeAi.uninstallModel(file),
              throwsA(
                isA<StateError>().having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(file),
                    contains(role.kind),
                    contains(role.call),
                  ),
                ),
              ),
            );

            expect(File(path).existsSync(), isTrue, reason: 'file kept');
            expect(
              await repository.loadModel(file),
              isNotNull,
              reason: 'record',
            );
            expect(role.active(manager), isNotNull, reason: 'still active');
            expect(
              await role.getActive(),
              same(live),
              reason: 'the live model was not closed',
            );
          }
        });
      }

      // A model of another role that is no longer active (replaced by an
      // install, or its identity cleared) stays cached and open until the
      // next getActive*; uninstallModel closes it before its file goes, as
      // that role's own uninstall closes the active one.
      for (final role in _Role.values) {
        for (final replaced in [true, false]) {
          final how = replaced
              ? 'replaced by another install'
              : 'whose identity was cleared';
          test('uninstallModel closes the cached ${role.name} model $how '
              'before its file goes', () async {
            await role.register();
            await role.install();
            final live = await role.getActive();
            final manager = FlutterEdgeAiPlugin.instance.modelManager;
            final file = role.active(manager)!.files.first.filename;
            final repository = ServiceRegistry.instance.modelRepository;
            final path = await installedPath(file);
            expect(File(path).existsSync(), isTrue, reason: 'installed');
            if (replaced) {
              await role.installOther();
            } else {
              await role.clear();
            }
            expect(
              role.active(manager)?.files.map((f) => f.filename) ?? const [],
              isNot(contains(file)),
              reason: 'no longer the active model',
            );
            expect(role.isClosed(live), isFalse, reason: 'still cached');

            await FlutterEdgeAi.uninstallModel(file);

            expect(role.isClosed(live), isTrue, reason: 'closed first');
            expect(File(path).existsSync(), isFalse);
            expect(await repository.loadModel(file), isNull);
          });
        }
      }

      test('a file another role starts reading while a cached model closes '
          'is refused right before the delete', () async {
        final backend = _FakeSttBackend();
        SttRegistry.instance.registerAll([backend]);
        await _installStt();
        await FlutterEdgeAi.getActiveStt();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        final spec = manager.activeSttModel!;
        final file = spec.files.first.filename;
        final path = await installedPath(file);
        expect(File(path).existsSync(), isTrue, reason: 'installed');
        await FlutterEdgeAi.clearActiveSttIdentity();
        final closing = Completer<void>();
        final release = Completer<void>();
        backend.built.single.onClose = () {
          closing.complete();
          return release.future;
        };

        final refused = expectLater(
          FlutterEdgeAi.uninstallModel(file),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('FlutterEdgeAi.uninstallStt()'),
            ),
          ),
        );
        await closing.future;
        await activateInstalledModel(manager, spec);
        release.complete();
        await refused;

        expect(File(path).existsSync(), isTrue, reason: 'file kept');
        expect(
          await ServiceRegistry.instance.modelRepository.loadModel(file),
          isNotNull,
          reason: 'record kept',
        );
        await FlutterEdgeAi.uninstallStt();
      });

      for (final replaced in [true, false]) {
        test(
          'uninstallModel closes the cached embedder after its file was '
          'installed again from elsewhere, '
          '${replaced ? 'then replaced' : 'then its identity cleared'}',
          () async {
            EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
            Future<void> fromFile(String dir) {
              final d = Directory('${documents.path}/$dir')..createSync();
              final model = File('${d.path}/emb.tflite')
                ..writeAsBytesSync(_fixtureBytes);
              final tokenizer = File('${d.path}/tok.json')
                ..writeAsBytesSync(_fixtureBytes);
              return FlutterEdgeAi.installEmbedder()
                  .modelFromFile(model.path, filename: 'emb.tflite')
                  .tokenizerFromFile(tokenizer.path, filename: 'tok.json')
                  .install();
            }

            await fromFile('first');
            final live = await FlutterEdgeAi.getActiveEmbedder();
            await fromFile('second');
            if (replaced) {
              await FlutterEdgeAi.installEmbedder()
                  .modelFromNetwork('https://example.com/b89/other.tflite')
                  .tokenizerFromNetwork('https://example.com/b89/other.json')
                  .install();
            } else {
              await FlutterEdgeAi.clearActiveEmbeddingIdentity();
            }
            expect(live.isClosed, isFalse, reason: 'still cached');

            await FlutterEdgeAi.uninstallModel('emb.tflite');

            expect(live.isClosed, isTrue, reason: 'closed by the uninstall');
            expect(
              await ServiceRegistry.instance.modelRepository.loadModel(
                'emb.tflite',
              ),
              isNull,
            );
          },
        );
      }

      // Two records naming one file (`filename:` aliases of the app's own
      // file): uninstalling one deletes only its record, so the embedder
      // reading the file under the other stays open, active or not, until
      // no record of it is left.
      Future<EmbeddingModel> Function(String) fileAliases() {
        final dir = Directory('${documents.path}/picked')..createSync();
        final model = File('${dir.path}/emb.tflite')
          ..writeAsBytesSync(_fixtureBytes);
        final tokenizer = File('${dir.path}/tok.json')
          ..writeAsBytesSync(_fixtureBytes);
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        return (name) async {
          await FlutterEdgeAi.installEmbedder()
              .modelFromFile(model.path, filename: '$name.tflite')
              .tokenizerFromFile(tokenizer.path, filename: '$name.json')
              .install();
          return FlutterEdgeAi.getActiveEmbedder();
        };
      }

      Future<void> installOtherEmbedder() => FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/b89/other.tflite')
          .tokenizerFromNetwork('https://example.com/b89/other.json')
          .install();

      test('an alias of the active embedder\'s file loses its record, and the '
          'active embedder stays open', () async {
        final alias = fileAliases();
        final live = await alias('first');
        expect(await alias('second'), same(live), reason: 'same paths: reused');

        await FlutterEdgeAi.uninstallModel('first.tflite');

        expect(live.isClosed, isFalse, reason: 'second still reads the file');
        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('first.tflite'), isNull);
        expect(await repository.loadModel('second.tflite'), isNotNull);
        await live.close();
      });

      test('an embedder reused under a second name is closed once neither '
          'name is installed', () async {
        final alias = fileAliases();
        final live = await alias('first');
        expect(await alias('second'), same(live), reason: 'same paths: reused');
        await installOtherEmbedder();

        await FlutterEdgeAi.uninstallModel('first.tflite');
        expect(live.isClosed, isFalse, reason: 'second still reads the file');
        await FlutterEdgeAi.uninstallModel('second.tflite');

        expect(live.isClosed, isTrue, reason: 'no record of its file left');
      });

      test('a file the cached embedder shares with the active one only '
          'through another file (one tokenizer) is not refused, and the '
          'cached embedder is closed', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        Future<void> install(String model) => FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/$model')
            .tokenizerFromNetwork(
              'https://example.com/b89/tokenizer.json',
              filename: 'shared.json',
            )
            .install();

        await install('old.tflite');
        final old = await FlutterEdgeAi.getActiveEmbedder();
        await install('new.tflite');

        await FlutterEdgeAi.uninstallModel('old.tflite');

        expect(old.isClosed, isTrue, reason: 'built from old.tflite');
        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('old.tflite'), isNull);
        expect(await repository.loadModel('shared.json'), isNotNull);
        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel?.name,
          isNotNull,
        );
      });

      test('uninstalling an embedder leaves another embedder that installed '
          'the same tokenizer whole: its model file, its tokenizer, its '
          'record', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        Future<void> install(String model) => FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/$model')
            .tokenizerFromNetwork(
              'https://example.com/b89/tokenizer.json',
              filename: 'shared.json',
            )
            .install();
        await install('old.tflite');
        final oldModel = await installedPath('old.tflite');
        final oldTokenizer = await installedPath('shared.json');
        await install('new.tflite');

        await FlutterEdgeAi.uninstallEmbedder();

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('new.tflite'), isNull);
        expect(await repository.loadModel('old.tflite'), isNotNull);
        expect(File(oldModel).existsSync(), isTrue);
        expect(await installedPath('shared.json'), oldTokenizer);
        expect(File(oldTokenizer).existsSync(), isTrue);
      });

      test('uninstalling an embedder leaves a speech model of another role '
          'installed from the same URL whole', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        await FlutterEdgeAi.installStt()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/stt_tok.json')
            .ofType(SttModelType.moonshine)
            .install();
        await FlutterEdgeAi.clearActiveSttIdentity();
        final sttModel = await installedPath('same.tflite');
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/emb_tok.json')
            .install();

        await FlutterEdgeAi.uninstallEmbedder();

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('same.tflite'), isNotNull);
        expect(await repository.loadModel('same__stt_tok.json'), isNotNull);
        expect(await installedPath('same.tflite'), sttModel);
        expect(File(sttModel).existsSync(), isTrue);
      });

      /// A restart: new services and a new manager, which restore the active
      /// models from what the last run stored (each file as a FileSource).
      /// The desktop shell is a process-wide singleton that keeps its manager,
      /// and it runs the same MobileModelManager: a new mobile shell is the
      /// restart for both.
      Future<void> restart() async {
        _resetRegistries();
        await ServiceRegistry.initialize(
          downloadService: _FixtureDownloadService(_fixtureBytes),
        );
        // A fresh shell: the desktop one is a process singleton with no reset;
        // both restore through the same MobileModelManager.
        FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      }

      test('after a restart, uninstalling an embedder still leaves another '
          'embedder that installed the same tokenizer whole', () async {
        Future<void> install(String model) => FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/$model')
            .tokenizerFromNetwork(
              'https://example.com/b89/tokenizer.json',
              filename: 'shared.json',
            )
            .install();
        await install('old.tflite');
        final oldModel = await installedPath('old.tflite');
        final oldTokenizer = await installedPath('shared.json');
        await install('new.tflite');
        final newModel = await installedPath('new.tflite');

        await restart();
        final restored =
            FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel!;
        expect(restored.files.first.source, isA<FileSource>());
        await FlutterEdgeAi.uninstallEmbedder();

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('new.tflite'), isNull);
        expect(File(newModel).existsSync(), isFalse);
        expect(await repository.loadModel('old.tflite'), isNotNull);
        expect(File(oldModel).existsSync(), isTrue);
        expect(await installedPath('shared.json'), oldTokenizer);
        expect(File(oldTokenizer).existsSync(), isTrue);
      });

      test('after a restart, the uninstall of an embedder whose shared '
          'tokenizer another embedder installed later takes its own '
          'installation, and leaves the other whole', () async {
        Future<void> install(String model) => FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/$model')
            .tokenizerFromNetwork(
              'https://example.com/b89/tokenizer.json',
              filename: 'shared.json',
            )
            .install();
        await install('old.tflite');
        final oldModel = await installedPath('old.tflite');
        await install('new.tflite');
        final newModel = await installedPath('new.tflite');
        final newTokenizer = await installedPath('shared.json');
        await install('old.tflite'); // active again, nothing written

        await restart();
        await FlutterEdgeAi.uninstallEmbedder();

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('old.tflite'), isNull);
        expect(File(oldModel).existsSync(), isFalse);
        expect(await repository.loadModel('new.tflite'), isNotNull);
        expect(File(newModel).existsSync(), isTrue);
        expect(File(newTokenizer).existsSync(), isTrue);
      });

      test('after a restart, the uninstall of a speech model whose file name '
          'an embedder installed later takes the speech model\'s own '
          'installation, and leaves the embedder whole', () async {
        await FlutterEdgeAi.installStt()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/stt_tok.json')
            .ofType(SttModelType.moonshine)
            .install();
        final sttTokenizer = await installedPath('same__stt_tok.json');
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/emb_tok.json')
            .install();
        await FlutterEdgeAi.clearActiveEmbeddingIdentity();
        final embModel = await installedPath('same.tflite');

        await restart();
        await FlutterEdgeAi.uninstallStt();

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('same__stt_tok.json'), isNull);
        expect(File(sttTokenizer).existsSync(), isFalse);
        expect(await installedPath('same.tflite'), embModel);
        expect(File(embModel).existsSync(), isTrue);
        expect(await repository.loadModel('same__emb_tok.json'), isNotNull);
      });

      /// Every file of the active [spec] is there.
      Future<bool> loadable(ModelSpec? spec) async {
        if (spec == null) return false;
        final paths = await FlutterEdgeAiPlugin.instance.modelManager
            .getModelFilePaths(spec);
        return paths != null &&
            paths.values.every((path) => File(path).existsSync());
      }

      Future<void> installSameUrlStt() => FlutterEdgeAi.installStt()
          .modelFromNetwork('https://example.com/b89/same.tflite')
          .tokenizerFromNetwork('https://example.com/b89/stt_tok.json')
          .ofType(SttModelType.moonshine)
          .install();
      Future<void> installSameUrlEmbedder() => FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/b89/same.tflite')
          .tokenizerFromNetwork('https://example.com/b89/emb_tok.json')
          .install();

      // Q3, one rule for every role (Sasha, 2026-12-08): an install that
      // replaces the active model of its own slot (role and main path; a
      // voice by its type) goes into its own directory, is made active, and
      // the old installation goes after it; the model the role's cache built
      // from the old one is closed first. A failed replacement keeps the old
      // one active and open.
      test('inference: a replacement without activating it is refused, and '
          'the active model stays active and open', () async {
        const role = _Replaced.inference;
        role.register();
        addTearDown(EngineRegistry.instance.reset);
        await role.clear();
        await role.install('https://example.com/b89');
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        final live = await role.getActive();
        final before = role.active(manager)!;
        final v2 = ServiceRegistry.instance.v2Storage!;
        final oldId = await v2.installationOf(before);

        await expectLater(
          FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
              .fromNetwork('https://example.com/b89v2/llm.task')
              .install(activate: false),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('install(activate: false) would replace llm.task'),
            ),
          ),
        );

        expect(role.isClosed(live), isFalse);
        expect(role.active(manager), before);
        expect(await v2.filesOfInstallation(oldId!), isNotNull);
        expect(await role.getActive(), same(live));
        await role.uninstall();
      });

      test('a replacement whose removal fails before the new model is active '
          'says so, leaves the old one active, and a second install makes the '
          'new one active', () async {
        const role = _Replaced.tts;
        role.register();
        await role.clear();
        await role.install('https://example.com/b89');
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        final live = await role.getActive();
        final before = role.active(manager)!;
        final shell = FlutterEdgeAiPlugin.instance;
        final removal = ttsRemovalOf(shell)!;
        // As when the old model's close runs past the gate's deadline.
        attachSlotModelCaches(
          shell,
          stt: sttRemovalOf(shell)!,
          tts: (names, remove) async => throw TimeoutException('close'),
        );
        addTearDown(
          () => attachSlotModelCaches(
            shell,
            stt: sttRemovalOf(shell)!,
            tts: removal,
          ),
        );

        await expectLater(
          role.install('https://example.com/b89v2'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('matcha is installed but not active'),
                contains('call install() again'),
              ),
            ),
          ),
        );
        expect(role.active(manager), before);
        expect(role.isClosed(live), isFalse);

        attachSlotModelCaches(shell, stt: sttRemovalOf(shell)!, tts: removal);
        await role.install('https://example.com/b89v2');
        expect(role.active(manager), isNot(before));
        expect(role.isClosed(live), isTrue);
        await role.uninstall();
      });

      test('an error from inside the replacement step (after the old model '
          'closed) is passed on unchanged', () async {
        const role = _Replaced.tts;
        role.register();
        await role.clear();
        await role.install('https://example.com/b89');
        await role.getActive();
        final shell = FlutterEdgeAiPlugin.instance;
        final removal = ttsRemovalOf(shell)!;
        addTearDown(
          () => attachSlotModelCaches(
            shell,
            stt: sttRemovalOf(shell)!,
            tts: removal,
          ),
        );
        attachSlotModelCaches(
          shell,
          stt: sttRemovalOf(shell)!,
          tts: (names, remove) async {
            await remove();
            throw StateError('from the step');
          },
        );

        await expectLater(
          role.install('https://example.com/b89v2'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'from the step',
            ),
          ),
        );
        attachSlotModelCaches(shell, stt: sttRemovalOf(shell)!, tts: removal);
        await role.uninstall();
      });

      for (final role in _Replaced.values) {
        test(
          '${role.name}: a replacement of the active model is made active, '
          'the old installation goes, and the cached model is closed',
          () async {
            role.register();
            addTearDown(EngineRegistry.instance.reset);
            await role.clear();
            await role.install('https://example.com/b89');
            final manager = FlutterEdgeAiPlugin.instance.modelManager;
            final live = await role.getActive();
            final before = role.active(manager)!;
            final v2 = ServiceRegistry.instance.v2Storage!;
            final oldId = await v2.installationOf(before);
            expect(oldId, isNotNull);
            // The same installation again replaces nothing: its model stays.
            await role.install('https://example.com/b89');
            expect(role.isClosed(live), isFalse, reason: 'installed again');
            expect(await role.getActive(), same(live));

            await role.install('https://example.com/b89v2');

            expect(
              role.isClosed(live),
              isTrue,
              reason: 'closed before its files go',
            );
            final after = role.active(manager)!;
            expect(after, isNot(before));
            expect(await v2.installationOf(after), isNot(oldId));
            expect(await v2.filesOfInstallation(oldId!), isNull);
            final next = await role.getActive();
            expect(next, isNot(same(live)));
            expect(role.isClosed(next), isFalse);
            await role.uninstall();
          },
        );

        for (final (what, base) in [
          ('another source', 'https://example.com/b89v2'),
          ('the same source', 'https://example.com/b89'),
        ])
          test(
            '${role.name}: a replacement from $what of an active model the '
            '2.8 path installed closes the model the cache built from it',
            () async {
              await useServicesOn28();
              role.register();
              addTearDown(EngineRegistry.instance.reset);
              await role.clear();
              await role.install('https://example.com/b89');
              ServiceRegistry.debugInstallStorageV2 = true;
              await restart();
              role.register();
              final manager = FlutterEdgeAiPlugin.instance.modelManager;
              final before = role.active(manager)!;
              expect(
                await ServiceRegistry.instance.v2Storage!.installationOf(
                  before,
                ),
                isNull,
                reason: 'installed on the 2.8 path',
              );
              final live = await role.getActive();

              // No expected size: nothing refuses it (decision A refuses only
              // under an expectation).
              await role.install(base);

              expect(
                role.isClosed(live),
                isTrue,
                reason: 'closed before its files go',
              );
              expect(role.active(manager), isNot(before));
              final next = await role.getActive();
              expect(next, isNot(same(live)));
              await role.uninstall();
            },
          );

        test('${role.name}: the manager API installs a network spec through '
            'install storage v2 (seam rule B), so the builder\'s install from '
            'the same source is that installation: the model the cache built '
            'stays open', () async {
          role.register();
          addTearDown(EngineRegistry.instance.reset);
          await role.clear();
          await FlutterEdgeAiPlugin.instance.modelManager
              .ensureModelReadyFromSpec(role.spec('https://example.com/b89'));
          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          expect(
            await ServiceRegistry.instance.v2Storage!.installationOf(
              role.active(manager)!,
            ),
            isNotNull,
          );
          final live = await role.getActive();

          await role.install('https://example.com/b89');

          expect(role.isClosed(live), isFalse);
          expect(await role.getActive(), same(live));
          await role.uninstall();
        });

        test('${role.name}: a failed replacement keeps the active model active '
            'and open', () async {
          role.register();
          addTearDown(EngineRegistry.instance.reset);
          await role.clear();
          await role.install('https://example.com/b89');
          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          final live = await role.getActive();
          final before = role.active(manager)!;

          await expectLater(
            role.install('https://example.com/broken'),
            throwsA(predicate((e) => '$e'.contains('download failed'))),
          );

          expect(role.isClosed(live), isFalse);
          expect(role.active(manager), before);
          expect(await role.getActive(), same(live));
          await role.uninstall();
        });
      }

      test('restore by installation: an active speech model restored after a '
          'restart reads its own files, so uninstalling an embedder of the '
          'same URL installed later leaves it loadable', () async {
        await installSameUrlStt();
        await installSameUrlEmbedder();

        await restart();
        await FlutterEdgeAi.uninstallEmbedder();

        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        expect(await loadable(manager.activeSttModel), isTrue);
      });

      test('restore by installation: an active embedder restored after a '
          'restart reads its own files, so uninstalling a speech model of '
          'the same URL installed later leaves it loadable', () async {
        await installSameUrlEmbedder();
        await installSameUrlStt();

        await restart();
        await FlutterEdgeAi.uninstallStt();

        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        expect(await loadable(manager.activeEmbeddingModel), isTrue);
      });

      test('restore by installation: an active inference model restored '
          'after a restart reads its own file, so uninstalling an embedder of '
          'the same URL installed later leaves it loadable', () async {
        await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork('https://example.com/b89/same.tflite')
            .install();
        await installSameUrlEmbedder();

        await restart();
        await FlutterEdgeAi.uninstallEmbedder();

        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        expect(await loadable(manager.activeInferenceModel), isTrue);
      });

      test('restore by installation: an active TTS model is restored from its '
          'installation', () async {
        await _installTts();

        await restart();

        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        expect(await loadable(manager.activeTtsModel), isTrue);
      });

      // TTS design B: a catalog bundle's files are the variant's, not the
      // type's manifest; a restart restores every one of them.
      List<String> activeVoiceFileNames() => [
        for (final f
            in FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel!.files)
          f.prefsKey,
      ];
      final beyondManifest = fixtures.TestTts(
        type: TtsModelType.inflect,
        extra: ['inflect_static_fp16.tflite'],
      );
      final names = [for (final f in beyondManifest.files) f.installFilename];

      test('a catalog TTS bundle with a file beyond its type\'s manifest is '
          'restored after a restart with every file, from its '
          'installation', () async {
        // A catalog install needs its catalog's provider (design 13.3).
        TtsRegistry.instance.registerAll([_FakeTtsBackend()]);
        await FlutterEdgeAi.installTts().fromCatalog(beyondManifest).install();

        await restart();

        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        expect(activeVoiceFileNames(), names);
        expect(await loadable(manager.activeTtsModel), isTrue);
      });

      /// What [body] has core say through `restoreNotice` (debugPrint).
      Future<List<String>> noticesOf(Future<void> Function() body) async {
        final printed = <String>[];
        final previous = debugPrint;
        debugPrint = (message, {wrapWidth}) => printed.add('$message');
        try {
          await body();
        } finally {
          debugPrint = previous;
        }
        return printed;
      }

      test('a TTS identity whose installation is not installed restores no '
          'voice, and says so', () async {
        // A catalog install needs its catalog's provider (design 13.3).
        TtsRegistry.instance.registerAll([_FakeTtsBackend()]);
        // The desktop shell keeps its manager and the voice an earlier test
        // made active.
        await FlutterEdgeAi.clearActiveTtsIdentity();
        await FlutterEdgeAi.installTts().fromCatalog(beyondManifest).install();
        final spec = FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel!;
        // Gone behind the identity's back.
        await ServiceRegistry.instance.v2Storage!.uninstall(spec);

        final notices = await noticesOf(restart);

        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel,
          isNull,
        );
        expect(
          notices,
          contains(contains('active TTS restore: its installation tts:')),
        );
        expect(notices, contains(contains('is not installed')));
      });

      test('a TTS identity naming an installation of another role restores '
          'no voice, and says so', () async {
        await installSameUrlEmbedder();
        final embedder =
            FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel!;
        final id = await ServiceRegistry.instance.v2Storage!.installationOf(
          embedder,
        );
        await ActiveIdentityStore.write(
          await SharedPreferences.getInstance(),
          ActiveIdentityKind.tts,
          {
            PreferencesKeys.activeInstallationId: id!,
            PreferencesKeys.activeTtsName: 'inflect',
            PreferencesKeys.activeTtsModelType: 'inflect',
          },
        );

        final notices = await noticesOf(restart);

        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel,
          isNull,
        );
        expect(notices, contains(contains('is not a voice of type inflect')));
      });

      test('a TTS identity whose installation lost a file restores no voice, '
          'and says so', () async {
        // A catalog install needs its catalog's provider (design 13.3).
        TtsRegistry.instance.registerAll([_FakeTtsBackend()]);
        // The desktop shell keeps its manager and the voice an earlier test
        // made active.
        await FlutterEdgeAi.clearActiveTtsIdentity();
        await FlutterEdgeAi.installTts().fromCatalog(beyondManifest).install();
        final spec = FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel!;
        final files = await ServiceRegistry.instance.v2Storage!.filesOf(spec);
        File(files!.values.last).deleteSync();

        final notices = await noticesOf(restart);

        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel,
          isNull,
        );
        // The start drops an installation with a file gone (decision F)
        // before the restore reads it.
        expect(notices, contains(contains('a file of it gone')));
      });

      test('a catalog voice runs on its catalog\'s provider though another '
          'claims it first (S1); the listing names its variant', () async {
        // The desktop shell keeps what it built across tests: closed here.
        addTearDown(FlutterEdgeAi.uninstallTts);
        final own = _FakeTtsBackend();
        final other = _OtherTtsBackend();
        TtsRegistry.instance.registerAll([other, own]);
        await FlutterEdgeAi.clearActiveTtsIdentity();
        final variant = fixtures.TestTts();
        await FlutterEdgeAi.installTts().fromCatalog(variant).install();

        await FlutterEdgeAi.getActiveTts();

        expect((own.built.length, other.built.length), (1, 0));
        final [voice] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.tts,
        );
        expect(voice.catalogVariant, variant.id);
      });

      test('a catalog install that pins the active voice closes the '
          'synthesizer another provider built from it; the next is built by '
          'its catalog\'s provider', () async {
        // The desktop shell keeps what it built across tests: closed here.
        addTearDown(FlutterEdgeAi.uninstallTts);
        final own = _FakeTtsBackend();
        final other = _OtherTtsBackend();
        TtsRegistry.instance.registerAll([other, own]);
        await FlutterEdgeAi.clearActiveTtsIdentity();
        final variant = fixtures.TestTts();
        // The app's own install of the same files: no pin.
        await FlutterEdgeAi.installTts()
            .fromNetwork(variant.baseUrl)
            .ofType(variant.type)
            .install();
        await FlutterEdgeAi.getActiveTts();
        expect((own.built.length, other.built.length), (0, 1));

        await FlutterEdgeAi.installTts().fromCatalog(variant).install();
        await FlutterEdgeAi.getActiveTts();

        final [voice] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.tts,
        );
        expect(voice.catalogVariant, variant.id, reason: 'one installation');
        expect(other.built.single.closeCalls, 1);
        expect((own.built.length, other.built.length), (1, 1));
      });

      test('a catalog install that pins the active voice to the provider '
          'that built it keeps the synthesizer open', () async {
        // The desktop shell keeps what it built across tests: closed here.
        addTearDown(FlutterEdgeAi.uninstallTts);
        final own = _FakeTtsBackend();
        TtsRegistry.instance.registerAll([own]);
        await FlutterEdgeAi.clearActiveTtsIdentity();
        final variant = fixtures.TestTts();
        await FlutterEdgeAi.installTts()
            .fromNetwork(variant.baseUrl)
            .ofType(variant.type)
            .install();
        final synthesizer = await FlutterEdgeAi.getActiveTts();

        await FlutterEdgeAi.installTts().fromCatalog(variant).install();

        expect(own.built.single.closeCalls, 0);
        expect(await FlutterEdgeAi.getActiveTts(), same(synthesizer));
      });

      test(
        'a catalog install whose provider was registered after the '
        'voice was built closes the synthesizer the earlier provider built',
        () async {
          // The desktop shell keeps what it built across tests: closed here.
          addTearDown(FlutterEdgeAi.uninstallTts);
          final early = _LateCatalogTtsBackend();
          TtsRegistry.instance.registerAll([early]);
          await FlutterEdgeAi.clearActiveTtsIdentity();
          final variant = fixtures.TestTts();
          await FlutterEdgeAi.installTts()
              .fromNetwork(variant.baseUrl)
              .ofType(variant.type)
              .install();
          await FlutterEdgeAi.getActiveTts();
          // A later initialize adds the catalog's provider; it now comes first
          // in the probe chain, but did not build the cached synthesizer.
          final own = _FakeTtsBackend();
          TtsRegistry.instance.registerAll([own]);
          // A load that reuses the cached synthesizer, not built by `own`.
          await FlutterEdgeAi.getActiveTts();

          await FlutterEdgeAi.installTts().fromCatalog(variant).install();
          await FlutterEdgeAi.getActiveTts();

          expect(early.built.single.closeCalls, 1);
          expect((own.built.length, early.built.length), (1, 1));
        },
      );

      test('an embedder reused after its catalog\'s backend was registered '
          'is still closed by the catalog install', () async {
        addTearDown(FlutterEdgeAi.uninstallEmbedder);
        EmbeddingRegistry.instance.reset();
        final early = _LateCatalogEmbeddingBackend();
        EmbeddingRegistry.instance.registerAll([early]);
        final variant = fixtures.TestEmbedder(
          model: fixtures.artifact('emb_late.tflite'),
          tokenizer: fixtures.artifact('emb_late_tok.model'),
        );
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork(variant.model.url)
            .tokenizerFromNetwork(variant.tokenizer!.url)
            .install();
        final first = await FlutterEdgeAi.getActiveEmbedder();
        // A later initialize adds the catalog's backend, first in the chain;
        // this load reuses the embedder `early` built.
        final own = _CatalogEmbeddingBackend('test_catalog');
        EmbeddingRegistry.instance.registerAll([own]);
        expect(await FlutterEdgeAi.getActiveEmbedder(), same(first));

        await FlutterEdgeAi.installEmbedder().fromCatalog(variant).install();
        final next = await FlutterEdgeAi.getActiveEmbedder();

        final installs = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        );
        expect(installs.map((i) => i.catalogVariant), [variant.id]);
        expect(next, isNot(same(first)));
        expect((own.describeCalls, early.describeCalls), (1, 1));
      });

      // Every role's load asks the pin, before and after
      // a restart (the active spec then names its files as FileSources and
      // the pin is found by their paths).
      Future<void> pinnedAtLoad({
        required void Function() registerBoth,
        required Future<void> Function() install,
        required Future<void> Function() load,
        required int Function() own,
        required int Function() other,
      }) async {
        // Providers an earlier test registered would answer instead.
        EngineRegistry.instance.reset();
        EmbeddingRegistry.instance.reset();
        SttRegistry.instance.reset();
        TtsRegistry.instance.reset();
        registerBoth();
        await install();
        await load();
        expect((own(), other()), (1, 0), reason: 'first load');

        await restart();
        registerBoth();
        await load();
        expect((own(), other()), (2, 0), reason: 'after a restart');
      }

      test('an LLM catalog install loads on its catalog\'s engine, before and '
          'after a restart', () async {
        final own = _CatalogEngine(fixtures.catalogName);
        final other = _CatalogEngine('other_catalog');
        addTearDown(() async {
          await FlutterEdgeAiPlugin.instance.initializedModel?.close();
          await FlutterEdgeAi.clearActiveInferenceIdentity();
        });
        await pinnedAtLoad(
          registerBoth: () => EngineRegistry.instance.registerAll([other, own]),
          install: () =>
              FlutterEdgeAi.installModelFromCatalog(fixtures.TestLlm('pinned'))
                  .install(),
          load: () async {
            await FlutterEdgeAiPlugin.instance.initializedModel?.close();
            await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
          },
          own: () => own.built.length,
          other: () => other.built.length,
        );
      });

      test('an STT catalog install loads on its catalog\'s backend, before and '
          'after a restart', () async {
        final own = _CatalogSttBackend('test_catalog');
        final other = _CatalogSttBackend('other_catalog');
        addTearDown(FlutterEdgeAi.uninstallStt);
        await pinnedAtLoad(
          registerBoth: () => SttRegistry.instance.registerAll([other, own]),
          install: () => FlutterEdgeAi.installStt()
              .fromCatalog(fixtures.TestStt())
              .install(),
          load: () async {
            final recognizer = await FlutterEdgeAi.getActiveStt();
            await recognizer.close();
          },
          own: () => own.built.length,
          other: () => other.built.length,
        );
      });

      test('an embedder catalog install loads on its catalog\'s backend, '
          'before and after a restart', () async {
        final own = _CatalogEmbeddingBackend('test_catalog');
        final other = _CatalogEmbeddingBackend('other_catalog');
        addTearDown(FlutterEdgeAi.uninstallEmbedder);
        await pinnedAtLoad(
          registerBoth: () =>
              EmbeddingRegistry.instance.registerAll([other, own]),
          install: () => FlutterEdgeAi.installEmbedder()
              .fromCatalog(
                fixtures.TestEmbedder(
                  model: fixtures.artifact('emb_pinned.tflite'),
                  tokenizer: fixtures.artifact('emb_pinned_tok.model'),
                ),
              )
              .install(),
          load: () async {
            final embedder = await FlutterEdgeAi.getActiveEmbedder();
            await embedder.close();
          },
          own: () => own.describeCalls,
          other: () => other.describeCalls,
        );
      });

      test('a catalog voice with no provider of its catalog registered is '
          'refused before any byte, and at load once its provider is gone, '
          'naming the catalog', () async {
        // The desktop shell keeps what it built across tests: closed here.
        addTearDown(FlutterEdgeAi.uninstallTts);
        TtsRegistry.instance.registerAll([_OtherTtsBackend()]);
        await FlutterEdgeAi.clearActiveTtsIdentity();
        _FixtureDownloadService.downloaded.clear();
        final refusal = throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains("installs only with ${fixtures.catalogName}'s provider"),
              contains('is not registered'),
              contains('Nothing was downloaded'),
            ),
          ),
        );

        await expectLater(
          FlutterEdgeAi.installTts().fromCatalog(fixtures.TestTts()).install(),
          refusal,
        );
        expect(_FixtureDownloadService.downloaded, isEmpty);
        expect(
          await FlutterEdgeAi.listInstallations(type: ModelManagementType.tts),
          isEmpty,
        );

        // Installed with its provider, which the app then no longer has.
        TtsRegistry.instance
          ..reset()
          ..registerAll([_FakeTtsBackend()]);
        await FlutterEdgeAi.installTts()
            .fromCatalog(fixtures.TestTts())
            .install();
        TtsRegistry.instance
          ..reset()
          ..registerAll([_OtherTtsBackend()]);

        await expectLater(
          FlutterEdgeAi.getActiveTts(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains("${fixtures.catalogName}'s catalog"),
                contains('which is not registered'),
              ),
            ),
          ),
        );
      });

      test(
        'an app\'s own voice runs on the first provider that claims it',
        () async {
          // The desktop shell keeps what it built across tests: closed here.
          addTearDown(FlutterEdgeAi.uninstallTts);
          final own = _FakeTtsBackend();
          final other = _OtherTtsBackend();
          TtsRegistry.instance.registerAll([own, other]);
          await FlutterEdgeAi.clearActiveTtsIdentity();
          await _installTts();

          await FlutterEdgeAi.getActiveTts();

          expect((own.built.length, other.built.length), (0, 1));
        },
      );

      test('a catalog voice that replaces the active one closes the '
          'synthesizer built from it; installing the same one again keeps '
          'it', () async {
        final backend = _FakeTtsBackend();
        TtsRegistry.instance.registerAll([backend]);
        // The desktop shell keeps its manager and the voice an earlier test
        // made active.
        await FlutterEdgeAi.clearActiveTtsIdentity();
        await FlutterEdgeAi.installTts()
            .fromCatalog(fixtures.TestTts())
            .install();
        final first = await FlutterEdgeAi.getActiveTts();

        await FlutterEdgeAi.installTts()
            .fromCatalog(fixtures.TestTts(revision: 'f' * 40))
            .install();

        expect(backend.built.first.closeCalls, 1);
        final second = await FlutterEdgeAi.getActiveTts();
        expect(second, isNot(same(first)));

        await FlutterEdgeAi.installTts()
            .fromCatalog(fixtures.TestTts(revision: 'f' * 40))
            .install();
        expect(backend.built.last.closeCalls, 0);
        expect(await FlutterEdgeAi.getActiveTts(), same(second));
        // The desktop shell keeps its synthesizer for the next test.
        await FlutterEdgeAi.uninstallTts();
      });

      // The 2.9 upgrade of an Inflect install 2.8 made (the type's manifest,
      // on the 2.8 path). Seam rule B: the catalog bundle, whatever its files,
      // is an installation of its own that takes the names it shares with the
      // 2.8 install; activated, its identity names it, and a restart restores
      // every file of it from its manifest.
      Future<void> installWith28() async {
        await useServicesOn28();
        // The desktop shell keeps its manager, and with it the voice an
        // earlier test made active.
        await FlutterEdgeAi.clearActiveTtsIdentity();
        await FlutterEdgeAi.installTts()
            .fromNetwork(beyondManifest.baseUrl)
            .ofType(TtsModelType.inflect)
            .install();
        ServiceRegistry.debugInstallStorageV2 = true;
        await restart();
        expect(activeVoiceFileNames(), TtsModelType.inflect.manifest);
        // A catalog install needs its catalog's provider (design 13.3).
        TtsRegistry.instance.registerAll([_FakeTtsBackend()]);
      }

      for (final (what, variant) in [('beyond', beyondManifest)]) {
        test('upgrade: a catalog TTS bundle $what its type\'s manifest, over '
            'an Inflect install 2.8 made and no longer active, is an '
            'installation of its own, restored after a restart with every '
            'file', () async {
          await installWith28();
          await FlutterEdgeAi.clearActiveTtsIdentity();

          await FlutterEdgeAi.installTts().fromCatalog(variant).install();
          final prefs = await SharedPreferences.getInstance();
          expect(
            ActiveIdentityStore.read(
              prefs,
              ActiveIdentityKind.tts,
            )![PreferencesKeys.activeInstallationId],
            isNotNull,
          );

          await restart();

          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          expect(activeVoiceFileNames(), [
            for (final f in variant.files) f.installFilename,
          ]);
          expect(await loadable(manager.activeTtsModel), isTrue);
        });
      }

      // Gate A (until 2c this was refused before it downloaded): PR 2c takes
      // the active voice's same-source 2.8 copies over, so the catalog
      // bundle installs over it and replaces it.
      test('upgrade: a catalog TTS bundle over the active voice 2.8 installed '
          'installs and replaces it, restored after a restart with every '
          'file', () async {
        await installWith28();
        final from28 = [
          for (final f
              in FlutterEdgeAiPlugin
                  .instance
                  .modelManager
                  .activeTtsModel!
                  .files)
            f.filename,
        ];
        _FixtureDownloadService.downloaded.clear();

        await FlutterEdgeAi.installTts().fromCatalog(beyondManifest).install();

        expect(
          _FixtureDownloadService.downloaded,
          hasLength(names.length - from28.length),
          reason: 'only the files 2.8 did not install are downloaded',
        );
        final legacy = SharedPreferencesModelRepository();
        for (final name in from28) {
          expect(await legacy.loadModel(name), isNull, reason: name);
        }
        expect(activeVoiceFileNames(), names);
        await restart();
        expect(activeVoiceFileNames(), names);
        expect(
          await loadable(
            FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel,
          ),
          isTrue,
        );
      });

      test(
        'restore by installation: an active model whose installation is '
        'gone is not restored from another model\'s file of its name',
        () async {
          await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
              .fromNetwork('https://example.com/b89/same.tflite')
              .install();
          final llmFile = await installedPath('same.tflite');
          await installSameUrlEmbedder();
          await FlutterEdgeAi.clearActiveEmbeddingIdentity();
          // Gone behind the app's back: the start check drops it.
          File(llmFile).deleteSync();

          await restart();

          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          expect(manager.activeInferenceModel, isNull);
        },
      );

      test('an identity with no installation (a 2.8 one) is not restored '
          'from a file of an install storage v2 installation', () async {
        await installSameUrlEmbedder();
        await FlutterEdgeAi.clearActiveEmbeddingIdentity();
        await ActiveIdentityStore.write(
          await SharedPreferences.getInstance(),
          ActiveIdentityKind.inference,
          {
            PreferencesKeys.activeInferenceModelType: ModelType.gemmaIt.name,
            PreferencesKeys.activeInferenceFileType: ModelFileType.task.name,
            PreferencesKeys.activeInferenceFilename: 'same.tflite',
            PreferencesKeys.activeInferenceSource: ModelSource.network(
              'https://example.com/b89/same.tflite',
            ).encode(),
          },
        );

        await restart();

        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        expect(manager.activeInferenceModel, isNull);
      });

      test('two uninstalls of one embedder at once leave a speech model of '
          'another role installed from the same URL whole', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        await FlutterEdgeAi.installStt()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/stt_tok.json')
            .ofType(SttModelType.moonshine)
            .install();
        await FlutterEdgeAi.clearActiveSttIdentity();
        final sttModel = await installedPath('same.tflite');
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/emb_tok.json')
            .install();

        await Future.wait([
          FlutterEdgeAi.uninstallEmbedder(),
          FlutterEdgeAi.uninstallEmbedder(),
        ]);

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await installedPath('same.tflite'), sttModel);
        expect(File(sttModel).existsSync(), isTrue);
        expect(await repository.loadModel('same__stt_tok.json'), isNotNull);
      });

      test('uninstallModel of a name two installations list takes that name '
          'from each, and nothing else of either', () async {
        await FlutterEdgeAi.installStt()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/stt_tok.json')
            .ofType(SttModelType.moonshine)
            .install();
        await FlutterEdgeAi.clearActiveSttIdentity();
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/b89/same.tflite')
            .tokenizerFromNetwork('https://example.com/b89/emb_tok.json')
            .install();
        await FlutterEdgeAi.clearActiveEmbeddingIdentity();
        final sttTokenizer = await installedPath('same__stt_tok.json');
        final embTokenizer = await installedPath('same__emb_tok.json');

        await FlutterEdgeAi.uninstallModel('same.tflite');

        final repository = ServiceRegistry.instance.modelRepository;
        expect(await repository.loadModel('same.tflite'), isNull);
        expect(await repository.loadModel('same__stt_tok.json'), isNotNull);
        expect(await repository.loadModel('same__emb_tok.json'), isNotNull);
        expect(File(sttTokenizer).existsSync(), isTrue);
        expect(File(embTokenizer).existsSync(), isTrue);
      });

      test('a role activated on the file while an earlier role\'s model '
          'closes is refused before its own model is closed', () async {
        final stt = _FakeSttBackend();
        final tts = _FakeTtsBackend();
        SttRegistry.instance.registerAll([stt]);
        TtsRegistry.instance.registerAll([tts]);
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await _installTts();
        final ttsSpec = manager.activeTtsModel!;
        final file = ttsSpec.files.first.filename;
        await FlutterEdgeAi.clearActiveTtsIdentity();
        // A recognizer on the same file name, no longer active.
        await FlutterEdgeAi.installStt()
            .modelFromNetwork('https://example.com/b89/$file')
            .tokenizerFromNetwork('https://example.com/b89/shared_stt.json')
            .ofType(SttModelType.moonshine)
            .install();
        await FlutterEdgeAi.getActiveStt();
        await FlutterEdgeAi.clearActiveSttIdentity();
        final closing = Completer<void>();
        final release = Completer<void>();
        stt.built.single.onClose = () {
          closing.complete();
          return release.future;
        };

        final refused = expectLater(
          FlutterEdgeAi.uninstallModel(file),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('FlutterEdgeAi.uninstallTts()'),
            ),
          ),
        );
        await closing.future;
        await activateInstalledModel(manager, ttsSpec);
        await FlutterEdgeAi.getActiveTts();
        release.complete();
        await refused;

        expect(
          tts.built.single.closeCalls,
          0,
          reason: 'the synthesizer of the active TTS model stays open',
        );
        await FlutterEdgeAi.uninstallTts();
      });

      test('an alias installed again from elsewhere no longer keeps the '
          'embedder open', () async {
        final alias = fileAliases();
        final live = await alias('first');
        expect(await alias('second'), same(live), reason: 'same paths: reused');
        // second now names another file, and nothing loaded it.
        final elsewhere = Directory('${documents.path}/elsewhere')
          ..createSync();
        await FlutterEdgeAi.installEmbedder()
            .modelFromFile(
              (File(
                '${elsewhere.path}/emb.tflite',
              )..writeAsBytesSync(_fixtureBytes)).path,
              filename: 'second.tflite',
            )
            .tokenizerFromFile(
              (File(
                '${elsewhere.path}/tok.json',
              )..writeAsBytesSync(_fixtureBytes)).path,
              filename: 'second.json',
            )
            .install();
        await installOtherEmbedder();

        await FlutterEdgeAi.uninstallModel('first.tflite');

        expect(live.isClosed, isTrue, reason: 'no record names its file now');
      });

      test('an embedder rebuilt on the same files keeps the names it was '
          'reused under', () async {
        final alias = fileAliases();
        final first = await alias('first');
        expect(await alias('second'), same(first));
        // The same paths, another request: a new embedder, under second.
        final rebuilt = await FlutterEdgeAi.getActiveEmbedder(
          supportImage: true,
        );
        expect(rebuilt, isNot(same(first)));
        await installOtherEmbedder();

        await FlutterEdgeAi.uninstallModel('second.tflite');
        expect(rebuilt.isClosed, isFalse, reason: 'first still reads it');
        await FlutterEdgeAi.uninstallModel('first.tflite');

        expect(rebuilt.isClosed, isTrue, reason: 'it reads first\'s files');
      });

      // A core copy that two records name: Android copies a bundled
      // resource under its resource name, which a download of that name is
      // too. Removing one record deletes the copy the other's model reads.
      Future<File> sharedCopy(String resourceName) async {
        debugBundledResourcesAreCopies = true;
        addTearDown(() => debugBundledResourcesAreCopies = null);
        await ServiceRegistry.instance.modelRepository.saveModel(
          repo.ModelInfo(
            id: 'alias.bin',
            source: BundledSource(resourceName),
            installedAt: DateTime(2026),
            sizeBytes: _fixtureBytes.length,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
          ),
        );
        return File(
          await ServiceRegistry.instance.fileSystemService.getReadTargetPath(
            resourceName,
          ),
        );
      }

      test('a record sharing the active embedder\'s core copy is refused, '
          'and the copy kept', () async {
        await useServicesOn28();
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        await _installEmbedder();
        final live = await FlutterEdgeAi.getActiveEmbedder();
        final copy = await sharedCopy('embedder.tflite');
        expect(copy.existsSync(), isTrue);

        await expectLater(
          FlutterEdgeAi.uninstallModel('alias.bin'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('FlutterEdgeAi.uninstallEmbedder()'),
            ),
          ),
        );

        expect(copy.existsSync(), isTrue);
        expect(live.isClosed, isFalse);
        await live.close();
      });

      test('a record sharing the copy installed and made active while a '
          'model closes is refused right before the delete', () async {
        await useServicesOn28();
        final stt = _FakeSttBackend();
        SttRegistry.instance.registerAll([stt]);
        await _installStt();
        await FlutterEdgeAi.getActiveStt();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        final file = manager.activeSttModel!.files.first.filename;
        await FlutterEdgeAi.clearActiveSttIdentity();
        final copy = await sharedCopy(file);
        final closing = Completer<void>();
        final release = Completer<void>();
        stt.built.single.onClose = () {
          closing.complete();
          return release.future;
        };

        final refused = expectLater(
          FlutterEdgeAi.uninstallModel('alias.bin'),
          throwsA(isA<StateError>()),
        );
        await closing.future;
        // Another record of the same copy, read by the active model now.
        await ServiceRegistry.instance.modelRepository.saveModel(
          repo.ModelInfo(
            id: 'late.bin',
            source: BundledSource(file),
            installedAt: DateTime(2026),
            sizeBytes: _fixtureBytes.length,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
          ),
        );
        await activateInstalledModel(
          manager,
          InferenceModelSpec(
            name: 'late',
            modelSource: BundledSource('late.bin'),
            modelType: ModelType.general,
            fileType: ModelFileType.task,
          ),
        );
        release.complete();
        await refused;

        expect(copy.existsSync(), isTrue, reason: 'the active model reads it');
        await FlutterEdgeAi.clearActiveInferenceIdentity();
      });

      test('a record sharing the copy that appears while an earlier role\'s '
          'model closes has its later role\'s cached model closed', () async {
        await useServicesOn28();
        final stt = _FakeSttBackend();
        final tts = _FakeTtsBackend();
        SttRegistry.instance.registerAll([stt]);
        TtsRegistry.instance.registerAll([tts]);
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await _installStt();
        await FlutterEdgeAi.getActiveStt();
        final sttFile = manager.activeSttModel!.files.first.filename;
        await FlutterEdgeAi.clearActiveSttIdentity();
        await sharedCopy(sttFile);
        final closing = Completer<void>();
        final release = Completer<void>();
        stt.built.single.onClose = () {
          closing.complete();
          return release.future;
        };

        final uninstall = FlutterEdgeAi.uninstallModel('alias.bin');
        await closing.future;
        // Meanwhile: a synthesizer built and cached, no longer active, and
        // one of its records now a bundled resource of the same copy.
        await _installTts();
        await FlutterEdgeAi.getActiveTts();
        final ttsFile = manager.activeTtsModel!.files.first.filename;
        await FlutterEdgeAi.clearActiveTtsIdentity();
        await ServiceRegistry.instance.modelRepository.saveModel(
          repo.ModelInfo(
            id: ttsFile,
            source: BundledSource(sttFile),
            installedAt: DateTime(2026),
            sizeBytes: _fixtureBytes.length,
            type: repo.ModelType.tts,
            hasLoraWeights: false,
          ),
        );
        release.complete();
        await uninstall;

        expect(
          tts.built.single.closeCalls,
          1,
          reason: 'it reads the copy the uninstall deleted',
        );
      });

      for (final role in [_Role.embedder, _Role.stt]) {
        test('a cached ${role.name} model reading a core copy another record '
            'shares is closed when that record is removed', () async {
          await useServicesOn28();
          await role.register();
          await role.install();
          final live = await role.getActive();
          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          final file = role.active(manager)!.files.first.filename;
          await role.clear();
          final copy = await sharedCopy(file);
          expect(copy.existsSync(), isTrue);

          await FlutterEdgeAi.uninstallModel('alias.bin');

          expect(role.isClosed(live), isTrue, reason: 'its copy is deleted');
          expect(copy.existsSync(), isFalse);
        });
      }

      test('uninstallEmbedder leaves a file the active inference model '
          'reads, with its record', () async {
        await useServicesOn28();
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        const url = 'https://example.com/b89/shared.tflite';
        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
        ).fromNetwork(url).install();
        // The same file, so the same record: now also the active embedder's.
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork(url)
            .tokenizerFromNetwork('https://example.com/b89/shared.json')
            .install();
        final file = File(
          await ServiceRegistry.instance.fileSystemService.getReadTargetPath(
            'shared.tflite',
          ),
        );
        final tokenizer = FlutterEdgeAi.activeEmbedderSpec!.files[1].filename;

        await FlutterEdgeAi.uninstallEmbedder();

        expect(file.existsSync(), isTrue, reason: 'the LLM reads it');
        expect(await FlutterEdgeAi.isModelInstalled('shared.tflite'), isTrue);
        expect(
          await ServiceRegistry.instance.modelRepository.loadModel(tokenizer),
          isNull,
          reason: 'the tokenizer only the embedder read',
        );

        await FlutterEdgeAi.uninstallModel('shared.tflite');

        expect(file.existsSync(), isFalse);
        expect(await FlutterEdgeAi.isModelInstalled('shared.tflite'), isFalse);
      });

      test('a built-in OS model, which reads no file, does not keep the '
          'embedder\'s file its carrier name matches', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        await _installEmbedder();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await activateInstalledModel(
          manager,
          InferenceModelSpec(
            name: 'nano',
            modelSource: NetworkSource(
              'https://example.com/b89/embedder.tflite',
            ),
            modelType: ModelType.general,
            fileType: ModelFileType.builtIn,
          ),
        );
        addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
        final file = File(
          await ServiceRegistry.instance.fileSystemService.getReadTargetPath(
            'embedder.tflite',
          ),
        );

        await FlutterEdgeAi.uninstallEmbedder();

        expect(file.existsSync(), isFalse);
        expect(
          await FlutterEdgeAi.isModelInstalled('embedder.tflite'),
          isFalse,
        );
      });

      test(
        'deleteModel of the active embedder held as another spec object '
        'deletes its files: this role\'s active model is no reader',
        () async {
          EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
          await _installEmbedder();
          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          final another = EmbeddingModelSpec(
            name: manager.activeEmbeddingModel!.name,
            modelSource: NetworkSource(
              'https://example.com/b89/embedder.tflite',
            ),
            tokenizerSource: NetworkSource(
              'https://example.com/b89/tokenizer.json',
            ),
          );
          expect(another, isNot(same(manager.activeEmbeddingModel)));

          await manager.deleteModel(another);

          expect(
            await FlutterEdgeAi.isModelInstalled('embedder.tflite'),
            isFalse,
          );
        },
      );

      test('a bundled record whose resource is gone is still uninstalled '
          'while an embedder is cached', () async {
        EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
        await _installEmbedder();
        final live = await FlutterEdgeAi.getActiveEmbedder();
        final repository = ServiceRegistry.instance.modelRepository;
        await repository.saveModel(
          repo.ModelInfo(
            id: 'gone.task',
            source: BundledSource('gone.task'),
            installedAt: DateTime(2026),
            sizeBytes: _fixtureBytes.length,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
          ),
        );

        await FlutterEdgeAi.uninstallModel('gone.task');

        expect(await repository.loadModel('gone.task'), isNull);
        expect(live.isClosed, isFalse, reason: 'built from other files');
        await live.close();
      });

      test(
        'uninstallModel still removes an inactive embedder\'s file',
        () async {
          EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend()]);
          await _installEmbedder();
          await FlutterEdgeAi.installEmbedder()
              .modelFromNetwork('https://example.com/b89/other.tflite')
              .tokenizerFromNetwork('https://example.com/b89/other.json')
              .install();
          final manager = FlutterEdgeAiPlugin.instance.modelManager;
          final repository = ServiceRegistry.instance.modelRepository;
          expect(
            manager.activeEmbeddingModel!.files.map((f) => f.filename),
            isNot(contains('embedder.tflite')),
            reason: 'the second install is the active embedder',
          );
          expect(await repository.loadModel('embedder.tflite'), isNotNull);

          await FlutterEdgeAi.uninstallModel('embedder.tflite');

          expect(await repository.loadModel('embedder.tflite'), isNull);
          expect(manager.activeEmbeddingModel, isNotNull);
        },
      );
    });
  }

  for (final shell in _Shell.values) {
    group('the decision role on the ${shell.name} shell', () {
      const url = 'https://example.com/pr10/laya_s256.task';

      setUp(() {
        shell.install();
        addTearDown(() => FlutterEdgeAi.clearActiveDecisionIdentity());
        // The desktop shell is a process singleton: what it cached goes.
        addTearDown(() => FlutterEdgeAi.uninstallDecisionModel());
        // Runs first: a lease a failed test left does not refuse the above.
        addTearDown(ModelLeases.reset);
      });

      test('an install with its size is active, and its provider '
          'builds the model from the installation\'s files, once', () async {
        final provider = _FakeDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);

        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url, expectedSize: _fixtureBytes.length)
            .install();

        expect(FlutterEdgeAi.hasActiveDecisionModel(), isTrue);
        expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'laya_s256');
        final model = await FlutterEdgeAi.getActiveDecisionModel();
        final files = provider.built.single.files;
        expect(files.installationId, installation.installationId);
        expect(File(files.path('laya_s256.task')).existsSync(), isTrue);
        expect(await FlutterEdgeAi.getActiveDecisionModel(), same(model));
        final [listed] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.decision,
        );
        expect(listed.installationId, installation.installationId);
        expect(listed.isActive, isTrue);
      });

      test('with no provider, or one that cannot run it here, nothing is '
          'downloaded', () async {
        _FixtureDownloadService.downloaded.clear();
        await expectLater(
          FlutterEdgeAi.installDecisionModel().fromNetwork(url).install(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('initialize(decisionModels:'),
            ),
          ),
        );
        DecisionModelRegistry.instance.registerAll([
          _FakeDecisionProvider(refusal: 'GLiNER does not run on the web'),
        ]);
        await expectLater(
          FlutterEdgeAi.installDecisionModel().fromNetwork(url).install(),
          throwsA(isA<DeciderUnsupportedException>()),
        );
        expect(_FixtureDownloadService.downloaded, isEmpty);
        expect(FlutterEdgeAi.hasActiveDecisionModel(), isFalse);
      });

      test('another size is refused before it is made active', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        await expectLater(
          FlutterEdgeAi.installDecisionModel()
              .fromNetwork(url, expectedSize: _fixtureBytes.length + 1)
              .install(),
          throwsA(isA<ModelValidationException>()),
        );
        expect(FlutterEdgeAi.hasActiveDecisionModel(), isFalse);
      });

      test(
        'uninstalling the active model closes it and its deciders',
        () async {
          DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
          await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
          final model = await FlutterEdgeAi.getActiveDecisionModel();
          final decider = await model.createDecider(
            question: 'Who answers?',
            options: [DeciderOption('billing'), DeciderOption('support')],
          );

          // A session whose close takes a while: the uninstall waits for it
          // before the files go.
          final session = (model as _FakeDecisionModel).sessions.single;

          await FlutterEdgeAi.uninstallDecisionModel();

          expect(session.closed, isTrue);
          expect(model.isClosed, isTrue);
          expect(decider.isClosed, isTrue);
          expect(FlutterEdgeAi.hasActiveDecisionModel(), isFalse);
          expect(
            await FlutterEdgeAi.listInstallations(
              type: ModelManagementType.decision,
            ),
            isEmpty,
          );
        },
      );

      test('a close that timed out for the app still holds the files: an '
          'uninstall right after waits for it to end', () async {
        debugCoreCloseLimit = const Duration(milliseconds: 20);

        addTearDown(() => debugCoreCloseLimit = null);

        final provider = _FakeDecisionProvider();

        DecisionModelRegistry.instance.registerAll([provider]);

        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();

        final model = await FlutterEdgeAi.getActiveDecisionModel();

        await model.createDecider(
          question: 'Who answers?',

          options: [DeciderOption('billing'), DeciderOption('support')],
        );

        final file = provider.built.single.files.path('laya_s256.task');

        // Its session takes 200 ms to close: the app's wait ends first.

        await expectLater(model.close(), throwsA(isA<TimeoutException>()));

        final uninstall = FlutterEdgeAi.uninstallDecisionModel();

        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(File(file).existsSync(), isTrue, reason: 'still closing');

        await uninstall;

        expect(File(file).existsSync(), isFalse);

        expect((model as _FakeDecisionModel).sessions.single.closed, isTrue);
      });

      test('an uninstall right after the app closes the model waits for its '
          'sessions to close before the files go', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
        final model = await FlutterEdgeAi.getActiveDecisionModel();
        await model.createDecider(
          question: 'Who answers?',
          options: [DeciderOption('billing'), DeciderOption('support')],
        );
        final session = (model as _FakeDecisionModel).sessions.single;

        unawaited(model.close());
        await FlutterEdgeAi.uninstallDecisionModel();

        expect(session.closed, isTrue);
        expect(model.closeModelCalls, 1);
      });

      test(
        'an engine failure closes the model through its cache: the next '
        'getActiveDecisionModel builds a new one, never the closing one',
        () async {
          final provider = _FakeDecisionProvider();
          DecisionModelRegistry.instance.registerAll([provider]);
          await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
          final model = await FlutterEdgeAi.getActiveDecisionModel();
          final decider = await model.createDecider(
            question: 'Who answers?',
            options: [DeciderOption('billing'), DeciderOption('support')],
          );

          final failing = decider.choose(
            DeciderInput(EmbeddingInput.text('x')),
          );
          // Asked while the failed model closes (its session close is slow).
          await pumpEventQueue();
          final next = FlutterEdgeAi.getActiveDecisionModel();

          await expectLater(failing, throwsA(isA<DeciderEngineException>()));
          expect(await next, isNot(same(model)));
          expect((await next).isClosed, isFalse);
          expect(model.isClosed, isTrue);
          expect(provider.openAtBuild, [0, 0], reason: 'built after it closed');
        },
      );

      test('uninstallModel by file name closes the decision model the cache '
          'still holds from it', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
        final model = await FlutterEdgeAi.getActiveDecisionModel();
        // No longer the active one, still held by the cache and the app.
        await FlutterEdgeAi.clearActiveDecisionIdentity();

        await FlutterEdgeAi.uninstallModel('laya_s256.task');

        expect(model.isClosed, isTrue);
      });

      test('a fromFile model a lease holds is not uninstalled; its record '
          'stays', () async {
        final provider = _FakeDecisionProvider();

        DecisionModelRegistry.instance.registerAll([provider]);

        final picked = File('${documents.path}/picked/laya_s512.task')
          ..createSync(recursive: true)
          ..writeAsBytesSync(_fixtureBytes);

        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromFile(picked.path)
            .install();

        final active = await FlutterEdgeAi.getActiveDecisionModel();

        final opened = await FlutterEdgeAi.openDecisionModel(
          installation.installationId,
        );

        await expectLater(
          FlutterEdgeAi.uninstallDecisionModel(),

          throwsA(isA<StateError>()),
        );

        expect(active.isClosed, isFalse);

        expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'laya_s512');

        await opened.close();

        await FlutterEdgeAi.uninstallDecisionModel();

        expect(FlutterEdgeAi.activeDecisionModelSpec, isNull);

        expect(picked.existsSync(), isTrue);
      });

      test('a decision model file under 1 MB installs and loads', () async {
        final provider = _FakeDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        final small = File('${documents.path}/picked/tiny.task')
          ..createSync(recursive: true)
          ..writeAsBytesSync(List.filled(4096, 7));

        await FlutterEdgeAi.installDecisionModel()
            .fromFile(small.path)
            .install();
        await FlutterEdgeAi.getActiveDecisionModel();

        expect(provider.built, hasLength(1));
      });

      test('a model the app is closing is not handed out again; the next is '
          'built once it has closed', () async {
        final provider = _FakeDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
        final model = await FlutterEdgeAi.getActiveDecisionModel();
        await model.createDecider(
          question: 'Who answers?',
          options: [DeciderOption('billing'), DeciderOption('support')],
        );

        final closing = model.close();
        final next = await FlutterEdgeAi.getActiveDecisionModel();
        await closing;

        expect(next, isNot(same(model)));
        expect(next.isClosed, isFalse);

        // Built once the closing one had closed: never two at once, and an

        // uninstall right after waits for that close.

        expect(provider.openAtBuild, [0, 0]);
      });

      test('a second installation is made active by its id, replacing the '
          'cached model', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        final first = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url)
            .install();
        final second = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork('https://example.com/pr10/gliner_s256.task')
            .install(activate: false);
        final model = await FlutterEdgeAi.getActiveDecisionModel();

        await FlutterEdgeAi.activateDecisionModel(second.installationId);
        final next = await FlutterEdgeAi.getActiveDecisionModel();

        expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'gliner_s256');
        expect(next, isNot(same(model)));
        expect(model.isClosed, isTrue);
        expect(first.installationId, isNot(second.installationId));
      });

      test('the active model is restored at the next start', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();

        _resetRegistries();
        await ServiceRegistry.initialize(
          downloadService: _FixtureDownloadService(_fixtureBytes),
        );
        final provider = _FakeDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();

        expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'laya_s256');
        expect(await FlutterEdgeAi.getActiveDecisionModel(), isNotNull);
        expect(provider.built.single.files.files, ['laya_s256.task']);
        final [listed] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.decision,
        );
        expect(
          provider.built.single.files.installationId,
          listed.installationId,
        );
      });

      test(
        'a fromFile model is restored at the next start, read in place',
        () async {
          DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
          final picked = File('${documents.path}/picked/laya_s512.task')
            ..createSync(recursive: true)
            ..writeAsBytesSync(_fixtureBytes);
          await FlutterEdgeAi.installDecisionModel()
              .fromFile(picked.path)
              .install();

          _resetRegistries();
          await ServiceRegistry.initialize(
            downloadService: _FixtureDownloadService(_fixtureBytes),
          );
          final provider = _FakeDecisionProvider();
          DecisionModelRegistry.instance.registerAll([provider]);
          shell.install();
          await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();

          expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'laya_s512');
          await FlutterEdgeAi.getActiveDecisionModel();
          expect(provider.built.last.files.path('laya_s512.task'), picked.path);
        },
      );

      test(
        'a model whose file is gone is not restored at the next start',
        () async {
          final provider = _FakeDecisionProvider();
          DecisionModelRegistry.instance.registerAll([provider]);
          await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
          await FlutterEdgeAi.getActiveDecisionModel();
          final file = provider.built.single.files.path('laya_s256.task');
          // Closed first: the desktop shell keeps what it built.
          await provider.built.single.close();
          File(file).deleteSync();

          _resetRegistries();
          await ServiceRegistry.initialize(
            downloadService: _FixtureDownloadService(_fixtureBytes),
          );
          FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
          await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();

          expect(FlutterEdgeAi.hasActiveDecisionModel(), isFalse);
        },
      );

      test('fromFile reads the app\'s file in place, by its install record, as '
          'the other roles do', () async {
        final provider = _FakeDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        final picked = File('${documents.path}/picked/laya_s512.task')
          ..createSync(recursive: true)
          ..writeAsBytesSync(_fixtureBytes);

        await FlutterEdgeAi.installDecisionModel()
            .fromFile(picked.path)
            .install();
        await FlutterEdgeAi.getActiveDecisionModel();

        expect(provider.built.single.files.path('laya_s512.task'), picked.path);
        expect(
          await ServiceRegistry.instance.modelRepository.loadModel(
            'laya_s512.task',
          ),
          isA<repo.ModelInfo>().having(
            (r) => r.type,
            'type',
            repo.ModelType.decision,
          ),
        );
      });

      group('fromCatalog', () {
        fixtures.TestDecision variant() => fixtures.TestDecision(
          size: _fixtureBytes.length,
          installFilename: 'laya_catalog.task',
        );

        test('installs the variant under its name and size, pinned to its '
            'catalog\'s provider, which builds it', () async {
          // A provider of another catalog, registered first and preferred.
          final other = _FakeDecisionProvider(priority: 10);
          final own = _CatalogDecisionProvider([variant()]);
          DecisionModelRegistry.instance.registerAll([other, own]);

          final installation = await FlutterEdgeAi.installDecisionModel()
              .fromCatalog(variant())
              .install();

          final spec = installation.spec;
          expect(spec.files.single.filename, 'laya_catalog.task');
          expect(spec.variantId, 'tiny-decision/s256');
          expect(spec.catalogName, fixtures.catalogName);
          final [listed] = await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.decision,
          );
          expect(listed.catalogVariant, 'tiny-decision/s256');
          await FlutterEdgeAi.getActiveDecisionModel();
          expect(own.built, hasLength(1));
          expect(other.built, isEmpty);
          expect(
            FlutterEdgeAi.catalog.variantById('tiny-decision/s256'),
            isA<DecisionVariant>(),
          );
        });

        test('without its catalog\'s provider, or with a variant that does not '
            'run here, nothing is downloaded', () async {
          _FixtureDownloadService.downloaded.clear();
          DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
          await expectLater(
            FlutterEdgeAi.installDecisionModel()
                .fromCatalog(variant())
                .install(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains(fixtures.catalogName),
              ),
            ),
          );
          DecisionModelRegistry.instance.registerAll([
            _CatalogDecisionProvider([variant()]),
          ]);
          await expectLater(
            FlutterEdgeAi.installDecisionModel()
                .fromCatalog(
                  fixtures.TestDecision(
                    size: _fixtureBytes.length,
                    backendsHere: const {},
                  ),
                )
                .install(),
            throwsUnsupportedError,
          );
          expect(_FixtureDownloadService.downloaded, isEmpty);
        });

        test('a preferred provider of another catalog that refuses the model '
            'does not refuse its catalog install', () async {
          final own = _CatalogDecisionProvider([variant()]);
          DecisionModelRegistry.instance.registerAll([
            _FakeDecisionProvider(refusal: 'not mine', priority: 10),
            own,
          ]);

          await FlutterEdgeAi.installDecisionModel()
              .fromCatalog(variant())
              .install();
          await FlutterEdgeAi.getActiveDecisionModel();

          expect(own.built, hasLength(1));
        });

        test('its catalog\'s provider that refuses or declines the model '
            'refuses the install before any byte', () async {
          _FixtureDownloadService.downloaded.clear();
          DecisionModelRegistry.instance.registerAll([
            _FakeDecisionProvider(),
            _CatalogDecisionProvider([variant()], refusal: 'cannot run'),
          ]);
          await expectLater(
            FlutterEdgeAi.installDecisionModel()
                .fromCatalog(variant())
                .install(),
            throwsA(isA<DeciderUnsupportedException>()),
          );
          DecisionModelRegistry.instance
            ..reset()
            ..registerAll([
              _FakeDecisionProvider(),
              _CatalogDecisionProvider([variant()], claims: false),
            ]);
          await expectLater(
            FlutterEdgeAi.installDecisionModel()
                .fromCatalog(variant())
                .install(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('is registered but declines this model'),
              ),
            ),
          );
          expect(_FixtureDownloadService.downloaded, isEmpty);
        });

        test('a catalog install of the files an app installed closes the '
            'model another provider built from them', () async {
          final same = fixtures.TestDecision(size: _fixtureBytes.length);
          final other = _FakeDecisionProvider(priority: 10);
          final own = _CatalogDecisionProvider([same]);
          DecisionModelRegistry.instance.registerAll([other, own]);
          await FlutterEdgeAi.installDecisionModel()
              .fromNetwork(same.model.url)
              .install();
          final before = await FlutterEdgeAi.getActiveDecisionModel();
          expect(other.built, hasLength(1));

          await FlutterEdgeAi.installDecisionModel()
              .fromCatalog(same)
              .install();

          expect(before.isClosed, isTrue);
          await FlutterEdgeAi.getActiveDecisionModel();
          expect(own.built, hasLength(1));
        });

        test('the active catalog model keeps its variant and catalog at the '
            'next start', () async {
          DecisionModelRegistry.instance.registerAll([
            _CatalogDecisionProvider([variant()]),
          ]);
          await FlutterEdgeAi.installDecisionModel()
              .fromCatalog(variant())
              .install();

          _resetRegistries();
          await ServiceRegistry.initialize(
            downloadService: _FixtureDownloadService(_fixtureBytes),
          );
          DecisionModelRegistry.instance.registerAll([
            _CatalogDecisionProvider([variant()]),
          ]);
          shell.install();
          await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();

          final restored = FlutterEdgeAi.activeDecisionModelSpec!;
          expect(restored.variantId, 'tiny-decision/s256');
          expect(restored.catalogName, fixtures.catalogName);
        });

        test('another size is refused; a later source clears it', () async {
          DecisionModelRegistry.instance.registerAll([
            _CatalogDecisionProvider([variant()]),
          ]);
          await expectLater(
            FlutterEdgeAi.installDecisionModel()
                .fromCatalog(
                  fixtures.TestDecision(size: _fixtureBytes.length + 1),
                )
                .install(),
            throwsA(isA<ModelValidationException>()),
          );
          final plain = await FlutterEdgeAi.installDecisionModel()
              .fromCatalog(variant())
              .fromNetwork(url)
              .install();
          expect(plain.spec.variantId, isNull);
          expect(plain.spec.files.single.filename, 'laya_s256.task');
        });
      });

      test('an uninstall of the active model a lease holds is refused before '
          'the model closes; its file stays', () async {
        final provider = _FakeDecisionProvider();

        DecisionModelRegistry.instance.registerAll([provider]);

        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url)
            .install();

        final active = await FlutterEdgeAi.getActiveDecisionModel();

        final opened = await FlutterEdgeAi.openDecisionModel(
          installation.installationId,
        );

        final file = provider.built.first.files.path('laya_s256.task');

        await expectLater(
          FlutterEdgeAi.uninstallDecisionModel(),

          throwsA(
            isA<StateError>().having(
              (e) => e.message,

              'message',

              contains('close the model opened with openDecisionModel'),
            ),
          ),
        );

        expect(active.isClosed, isFalse);

        expect(File(file).existsSync(), isTrue);

        await opened.close();

        await FlutterEdgeAi.uninstallDecisionModel();

        expect(File(file).existsSync(), isFalse);
      });

      test('openDecisionModel opens a second model beside the active one, '
          'never cached, and holds its file until it closes', () async {
        final provider = _FakeDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
        final second = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork('https://example.com/decision/gliner_s256.task')
            .install(activate: false);
        final active = await FlutterEdgeAi.getActiveDecisionModel();

        final opened = await FlutterEdgeAi.openDecisionModel(
          second.installationId,
        );
        final again = await FlutterEdgeAi.openDecisionModel(
          second.installationId,
        );

        expect(opened.spec.name, 'gliner_s256');
        expect(again, isNot(same(opened)));
        expect(active.isClosed, isFalse);
        expect(provider.built.last.files.installationId, second.installationId);
        await expectLater(
          FlutterEdgeAi.uninstallDecisionModel(second.installationId),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('openDecisionModel'),
            ),
          ),
        );

        await opened.close();
        await again.close();
        await FlutterEdgeAi.uninstallDecisionModel(second.installationId);
        expect(active.isClosed, isFalse);
      });

      test(
        'an openDecisionModel model whose engine close fails releases its '
        'lease: the close throws, and the installation can be uninstalled',
        () async {
          final provider = _FakeDecisionProvider();
          DecisionModelRegistry.instance.registerAll([provider]);
          final installation = await FlutterEdgeAi.installDecisionModel()
              .fromNetwork(url)
              .install(activate: false);
          final opened = await FlutterEdgeAi.openDecisionModel(
            installation.installationId,
          );
          provider.built.last.closeError = StateError('close failed');

          await expectLater(
            opened.close(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                'close failed',
              ),
            ),
          );
          expect(opened.isClosed, isTrue);

          await FlutterEdgeAi.uninstallDecisionModel(
            installation.installationId,
          );
          expect(
            (await FlutterEdgeAi.listInstallations()).map(
              (i) => i.installationId,
            ),
            isNot(contains(installation.installationId)),
          );
        },
      );

      test('openDecisionModel needs a provider whose models can be open side '
          'by side; a refused open holds nothing', () async {
        final provider = _SingleModelDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url)
            .install();

        await expectLater(
          FlutterEdgeAi.openDecisionModel(installation.installationId),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              contains('MultiModelEngine'),
            ),
          ),
        );
        expect(provider.built, isEmpty);
        await FlutterEdgeAi.uninstallDecisionModel(installation.installationId);
      });

      test('getActiveDecisionModel builds with a provider whose models cannot '
          'be open side by side', () async {
        final provider = _SingleModelDecisionProvider();
        DecisionModelRegistry.instance.registerAll([provider]);
        await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();

        await FlutterEdgeAi.getActiveDecisionModel();

        expect(provider.built, hasLength(1));
      });

      test('a lease asked for an installation that its files no longer are '
          'is refused: a replacement between lookup and lease', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url)
            .install();

        await expectLater(
          acquireLeaseOf(
            installation.spec,
            holder: 'FlutterEdgeAi.openDecisionModel',
            installationId: '${installation.installationId}x',
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('installed again while it was being opened'),
            ),
          ),
        );
        final lease = await acquireLeaseOf(
          installation.spec,
          holder: 'FlutterEdgeAi.openDecisionModel',
          installationId: installation.installationId,
        );
        lease.release();
      });

      test(
        'openDecisionModel refuses an installation that is not installed',
        () async {
          DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
          final installation = await FlutterEdgeAi.installDecisionModel()
              .fromNetwork(url)
              .install();
          final store = SharedPreferencesInstallStateStore();
          final key = 'inst_${installation.installationId}';
          await store.put(
            key,
            (await store.read(key))!
                .replaceFirst('"state":"installed"', '"state":"damaged"'),
          );

          await expectLater(
            FlutterEdgeAi.openDecisionModel(installation.installationId),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('is damaged, so it is not opened'),
              ),
            ),
          );
        },
      );

      test(
        'openDecisionModel refuses an installation whose file is gone',
        () async {
          final provider = _FakeDecisionProvider();
          DecisionModelRegistry.instance.registerAll([provider]);
          final installation = await FlutterEdgeAi.installDecisionModel()
              .fromNetwork(url)
              .install();
          await FlutterEdgeAi.getActiveDecisionModel();
          File(provider.built.single.files.path('laya_s256.task')).deleteSync();

          await expectLater(
            FlutterEdgeAi.openDecisionModel(installation.installationId),
            throwsA(isA<StateError>()),
          );
          expect(provider.built, hasLength(1));
        },
      );

      test(
        'openDecisionModel hands the provider the backend asked for',
        () async {
          final provider = _FakeDecisionProvider();
          DecisionModelRegistry.instance.registerAll([provider]);
          final installation = await FlutterEdgeAi.installDecisionModel()
              .fromNetwork(url)
              .install();

          final opened = await FlutterEdgeAi.openDecisionModel(
            installation.installationId,
            preferredBackend: PreferredBackend.cpu,
          );

          expect(
            provider.configs.single.preferredBackend,
            PreferredBackend.cpu,
          );
          await opened.close();
        },
      );

      test('openDecisionModel refuses a damaged installation as activation '
          'does', () async {
        DecisionModelRegistry.instance.registerAll([_FakeDecisionProvider()]);
        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url)
            .install();
        // A manifest its spec cannot be rebuilt from: its file trimmed.
        final store = SharedPreferencesInstallStateStore();
        final key = 'inst_${installation.installationId}';
        final json =
            jsonDecode((await store.read(key))!) as Map<String, Object?>;
        json['files'] = <Object?>[];
        await store.put(key, jsonEncode(json));

        await expectLater(
          FlutterEdgeAi.openDecisionModel(installation.installationId),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('is damaged, so it is not opened'),
            ),
          ),
        );
      });

      test('openDecisionModel refuses another role\'s id, and a failed build '
          'holds nothing', () async {
        DecisionModelRegistry.instance.registerAll([
          _FakeDecisionProvider(failBuild: true),
        ]);
        final installation = await FlutterEdgeAi.installDecisionModel()
            .fromNetwork(url)
            .install();
        await expectLater(
          FlutterEdgeAi.openDecisionModel(installation.installationId),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'the engine did not load',
            ),
          ),
        );
        await FlutterEdgeAi.uninstallDecisionModel(installation.installationId);

        final embedder = await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/d2/e.tflite')
            .tokenizerFromNetwork('https://example.com/d2/e.json')
            .install(activate: false);
        await expectLater(
          FlutterEdgeAi.openDecisionModel(embedder.installationId),
          throwsArgumentError,
        );
      });
    });
  }

  for (final shell in _Shell.values) {
    group('the custom role and leases on the ${shell.name} shell', () {
      const modelUrl = 'https://example.com/custom/yolo.tflite';
      const labelsUrl = 'https://example.com/custom/labels.txt';

      setUp(() {
        shell.install();
        addTearDown(ModelLeases.reset);
      });

      Future<CustomInstallation> installYolo({int? size}) =>
          FlutterEdgeAi.installCustomModel(name: 'yolo')
              .fromNetwork(modelUrl, expectedSize: size ?? _fixtureBytes.length)
              .fromNetwork(labelsUrl)
              .install();

      test('an install of two files is found by its name, its files by '
          'theirs', () async {
        final installation = await installYolo();

        expect(installation.modelId, 'yolo');
        expect(installation.paths.keys, ['yolo.tflite', 'labels.txt']);
        expect(installation.path, installation.paths['yolo.tflite']);
        for (final path in installation.paths.values) {
          expect(File(path).readAsBytesSync(), _fixtureBytes);
        }
        final found = await FlutterEdgeAi.customInstallation('yolo');
        expect(found.installationId, installation.installationId);
        expect(found.paths, installation.paths);
        final [listed] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.custom,
        );
        expect(listed.installationId, installation.installationId);
        expect(listed.displayName, 'yolo');
      });

      test('the files keep the names given, side by side, as formats that '
          'name their siblings need', () async {
        final installation = await FlutterEdgeAi.installCustomModel(name: 'net')
            .fromNetwork('https://example.com/custom/model.onnx')
            .fromNetwork('https://example.com/custom/model.onnx_data')
            .install();

        final model = installation.paths['model.onnx']!;
        final data = installation.paths['model.onnx_data']!;
        expect(p.basename(model), 'model.onnx');
        expect(p.basename(data), 'model.onnx_data');
        expect(p.dirname(model), p.dirname(data));
      });

      test('a lease taken while a new version with other file names downloads '
          'refuses its install; one installation of the name stays', () async {
        final first = await installYolo();

        ModelLease? lease;

        _FixtureDownloadService.duringNext = () async {
          lease = await first.acquire(holder: 'detector');
        };

        await expectLater(
          FlutterEdgeAi.installCustomModel(name: 'yolo')
              .fromNetwork('https://example.com/custom/yolo_v2.tflite')
              .install(),

          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('detector'),
            ),
          ),
        );

        expect(
          await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.custom,
          ),

          hasLength(1),
        );

        lease!.release();
      });

      test('a second install of a name replaces the first, a download by a '
          'picked file and back', () async {
        final picked = File('${documents.path}/picked/other.tflite')
          ..createSync(recursive: true)
          ..writeAsBytesSync(_fixtureBytes);
        Future<List<InstallationInfo>> listed() =>
            FlutterEdgeAi.listInstallations(type: ModelManagementType.custom);

        final downloaded = await installYolo();
        final downloadedFile = downloaded.paths['yolo.tflite']!;
        await FlutterEdgeAi.installCustomModel(name: 'yolo')
            .fromFile(picked.path)
            .install();
        expect(await listed(), hasLength(1));
        expect((await FlutterEdgeAi.customInstallation('yolo')).paths, {
          'other.tflite': picked.path,
        });
        expect(File(downloadedFile).existsSync(), isFalse);

        await installYolo();
        expect(await listed(), hasLength(1));
        expect((await FlutterEdgeAi.customInstallation('yolo')).paths.keys, [
          'yolo.tflite',
          'labels.txt',
        ]);
        expect(picked.existsSync(), isTrue, reason: "the app's own file");
      });

      test('a name ending in "_" and a file starting with one are recorded '
          'apart from any other split', () {
        String recorded(String model, String file) => CustomModelFile(
          source: ModelSource.network('https://example.com/x/$file'),

          modelName: model,
        ).filename;

        expect(recorded('a_', '_b'), 'custom.a_/_b');

        expect(recorded('a_', '_b'), isNot(recorded('a', '__b')));
      });

      test('names that differ only in case, a name too long and a URL with '
          'no file name are refused', () {
        CustomModelFile file(String url) =>
            CustomModelFile(source: ModelSource.network(url), modelName: 'net');

        expect(
          () => CustomModelSpec(
            name: 'net',

            files: [
              file('https://example.com/a/Model.bin'),

              file('https://example.com/b/model.bin'),
            ],
          ),

          throwsArgumentError,
        );

        expect(() => checkCustomModelName('x' * 250), throwsArgumentError);

        expect(
          () => file('https://example.com/${'y' * 256}'),
          throwsArgumentError,
        );

        expect(() => file('https://example.com'), throwsArgumentError);
      });

      test(
        'a file named with its record\'s prefix is refused, not stripped',
        () {
          expect(
            () => CustomModelFile(
              source: ModelSource.network('https://example.com/custom/x.bin'),
              modelName: 'net',
              name: 'custom.net/x.bin',
            ),
            throwsArgumentError,
          );
        },
      );

      test('its records are its own: a custom "matcha" with config.json is not '
          'a TTS voice\'s file', () async {
        final picked = File('${documents.path}/picked/config.json')
          ..createSync(recursive: true)
          ..writeAsBytesSync(_fixtureBytes);
        await FlutterEdgeAi.installCustomModel(name: 'matcha')
            .fromFile(picked.path)
            .install();
        addTearDown(() => FlutterEdgeAi.uninstallCustomModel('matcha'));

        final records = ServiceRegistry.instance.modelRepository;
        expect(await records.loadModel('matcha__config.json'), isNull);
        expect(await records.loadModel('custom.matcha/config.json'), isNotNull);
      });

      test('another size is refused and nothing is installed', () async {
        await expectLater(
          installYolo(size: _fixtureBytes.length + 1),
          throwsA(isA<ModelValidationException>()),
        );
        await expectLater(
          FlutterEdgeAi.customInstallation('yolo'),
          throwsStateError,
        );
      });

      test('a name is a portable file name without "__"; an unknown one is '
          'not found', () async {
        for (final file in ['../../state.json', 'a/b.bin', '..']) {
          expect(
            () =>
                FlutterEdgeAi.installCustomModel(name: 'yolo')
                    .fromNetwork(modelUrl, filename: file),
            throwsArgumentError,
            reason: file,
          );
        }
        for (final name in ['', 'a/b', 'a__b']) {
          expect(
            () => FlutterEdgeAi.installCustomModel(name: name),
            throwsArgumentError,
            reason: name,
          );
        }
        await expectLater(
          FlutterEdgeAi.customInstallation('nothing'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('Model not found'),
            ),
          ),
        );
      });

      test('a lease refuses the uninstall and a new install of the name until '
          'it is released', () async {
        final installation = await installYolo();
        final lease = await installation.acquire(holder: 'detector');
        expect(lease.path('yolo.tflite'), installation.path);
        expect(await lease.readBytes('labels.txt'), _fixtureBytes);

        for (final refused in [
          () => FlutterEdgeAi.uninstallCustomModel('yolo'),
          () =>
              FlutterEdgeAi.installCustomModel(name: 'yolo')
                  .fromNetwork('https://example.com/custom/v2/yolo.tflite')
                  .install(),
          () => FlutterEdgeAi.uninstallModel('custom.yolo/labels.txt'),
        ]) {
          await expectLater(
            refused(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('detector'),
              ),
            ),
          );
        }
        expect(File(installation.path).existsSync(), isTrue);

        lease.release();
        expect(() => lease.path('yolo.tflite'), throwsStateError);
        await FlutterEdgeAi.uninstallCustomModel('yolo');
        expect(File(installation.path).existsSync(), isFalse);
        await expectLater(
          FlutterEdgeAi.customInstallation('yolo'),
          throwsStateError,
        );
      });

      test(
        'a second install of the name replaces the first, new first',
        () async {
          final first = await installYolo();
          final second = await FlutterEdgeAi.installCustomModel(name: 'yolo')
              .fromNetwork('https://example.com/custom/v2/yolo.tflite')
              .install();

          expect(second.installationId, isNot(first.installationId));
          expect(File(first.path).existsSync(), isFalse);
          final found = await FlutterEdgeAi.customInstallation('yolo');
          expect(found.paths.keys, ['yolo.tflite']);
          expect(found.installationId, second.installationId);
        },
      );

      test('fromFile reads the app\'s files in place by their records, named '
          'after the model, and its uninstall keeps them', () async {
        File pick(String name) => File('${documents.path}/picked/$name')
          ..createSync(recursive: true)
          ..writeAsBytesSync(_fixtureBytes);
        final model = pick('det.tflite');
        final labels = pick('labels.txt');

        final installation = await FlutterEdgeAi.installCustomModel(name: 'det')
            .fromFile(model.path)
            .fromFile(labels.path)
            .install();

        expect(installation.paths, {
          'det.tflite': model.path,
          'labels.txt': labels.path,
        });
        expect(
          await ServiceRegistry.instance.modelRepository.loadModel(
            'custom.det/labels.txt',
          ),
          isA<repo.ModelInfo>().having(
            (r) => r.type,
            'type',
            repo.ModelType.custom,
          ),
        );
        final lease = await installation.acquire();
        await expectLater(
          FlutterEdgeAi.uninstallModel('custom.det/labels.txt'),
          throwsStateError,
        );
        lease.release();

        // A later version installed by download takes the name, and the
        // earlier version's records go.
        await FlutterEdgeAi.installCustomModel(name: 'det')
            .fromNetwork('https://example.com/custom/det.tflite')
            .install();
        expect(
          await ServiceRegistry.instance.modelRepository.loadModel(
            'custom.det/labels.txt',
          ),
          isNull,
        );
        expect(labels.existsSync(), isTrue);
        await FlutterEdgeAi.uninstallCustomModel('det');
        expect(model.existsSync(), isTrue);
        await expectLater(
          FlutterEdgeAi.customInstallation('det'),
          throwsStateError,
        );
      });
    });
  }

  for (final shell in _Shell.values) {
    group('the imageGen role on the ${shell.name} shell', () {
      const checkpointUrl = 'https://example.com/sd/sd_turbo.gguf';
      const taesdUrl = 'https://example.com/sd/taesd.gguf';
      const checkpoint = ModelFileRole('checkpoint');

      setUp(() {
        shell.install();
        addTearDown(() => FlutterEdgeAi.clearActiveImageGenIdentity());
        // The desktop shell is a process singleton: what it cached goes.
        addTearDown(() => FlutterEdgeAi.uninstallImageGenerator());
      });

      ImageGenInstallationBuilder sdTurbo({int? size}) =>
          FlutterEdgeAi.installImageGenerator()
              .fromNetwork(
                checkpointUrl,
                role: checkpoint,
                expectedSize: size ?? _fixtureBytes.length,
              )
              .fromNetwork(taesdUrl);

      test('an uninstall of the active generator a lease holds is refused '
          'before the generator closes; its files stay', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        final installation = await sdTurbo().install();
        final active = await FlutterEdgeAi.getActiveImageGenerator();
        final lease = await acquireLeaseOf(
          installation.spec,
          holder: 'a test lease',
          installationId: installation.installationId,
        );

        await expectLater(
          FlutterEdgeAi.uninstallImageGenerator(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('a test lease'),
            ),
          ),
        );
        expect(active.isClosed, isFalse);

        lease.release();
        await FlutterEdgeAi.uninstallImageGenerator();
        expect(active.isClosed, isTrue);
      });

      test('two files of one name from different places install under the '
          'names given', () async {
        final provider = _FakeImageGeneratorProvider();
        ImageGeneratorRegistry.instance.registerAll([provider]);

        await FlutterEdgeAi.installImageGenerator()
            .fromNetwork(
              'https://example.com/sd/unet/model.gguf',
              filename: 'unet.gguf',
              role: checkpoint,
            )
            .fromNetwork(
              'https://example.com/sd/vae/model.gguf',
              filename: 'vae.gguf',
            )
            .install();
        await FlutterEdgeAi.getActiveImageGenerator();

        expect(provider.built.single.files.files, ['unet.gguf', 'vae.gguf']);
        expect(
          () => FlutterEdgeAi.installImageGenerator().fromNetwork(
            checkpointUrl,
            filename: '../x.gguf',
          ),
          throwsArgumentError,
        );
      });

      test('the same checkpoint with a companion from elsewhere is another '
          'generator', () async {
        final provider = _FakeImageGeneratorProvider();

        ImageGeneratorRegistry.instance.registerAll([provider]);

        File pick(String dir, String name) =>
            File('${documents.path}/$dir/$name')
              ..createSync(recursive: true)
              ..writeAsBytesSync(_fixtureBytes);

        final model = pick('m', 'sd_turbo.gguf');

        await FlutterEdgeAi.installImageGenerator()
            .fromFile(model.path, role: checkpoint)
            .fromFile(pick('a', 'taesd.gguf').path)
            .install();

        final first = await FlutterEdgeAi.getActiveImageGenerator();

        await FlutterEdgeAi.installImageGenerator()
            .fromFile(model.path, role: checkpoint)
            .fromFile(pick('b', 'taesd.gguf').path)
            .install();

        final second = await FlutterEdgeAi.getActiveImageGenerator();

        expect(second, isNot(same(first)));

        expect(first.isClosed, isTrue);
      });

      test('a generator the app is closing is not handed out; the next is '
          'built once it has closed', () async {
        final gate = Completer<void>();

        final provider = _FakeImageGeneratorProvider()..closeGate = gate.future;

        ImageGeneratorRegistry.instance.registerAll([provider]);

        await sdTurbo().install();

        final old = await FlutterEdgeAi.getActiveImageGenerator();

        final closing = old.close();

        final next = FlutterEdgeAi.getActiveImageGenerator();

        await pumpEventQueue();

        expect(provider.built, hasLength(1), reason: 'not while it closes');

        gate.complete();

        await closing;

        expect(await next, isNot(same(old)));

        expect(provider.openAtBuild, [0, 0]);
      });

      test('a close that timed out for the app still holds the files: an '
          'uninstall right after waits for it to end', () async {
        debugCoreCloseLimit = const Duration(milliseconds: 20);

        addTearDown(() => debugCoreCloseLimit = null);

        final gate = Completer<void>();

        final provider = _FakeImageGeneratorProvider()..closeGate = gate.future;

        ImageGeneratorRegistry.instance.registerAll([provider]);

        await sdTurbo().install();

        final generator = await FlutterEdgeAi.getActiveImageGenerator();

        final file = provider.built.single.files.path('taesd.gguf');

        await expectLater(generator.close(), throwsA(isA<TimeoutException>()));

        final uninstall = FlutterEdgeAi.uninstallImageGenerator();

        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(File(file).existsSync(), isTrue, reason: 'still closing');

        gate.complete();

        await uninstall;

        expect(File(file).existsSync(), isFalse);
      });

      test('uninstallModel by file name closes the generator the cache still '
          'holds from it', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        await sdTurbo().install();
        final generator = await FlutterEdgeAi.getActiveImageGenerator();
        await FlutterEdgeAi.clearActiveImageGenIdentity();

        await FlutterEdgeAi.uninstallModel('taesd.gguf');

        expect(generator.isClosed, isTrue);
      });

      test('an install of two files with their roles and sizes is active, '
          'and its provider builds the generator from the installation\'s '
          'files, once', () async {
        final provider = _FakeImageGeneratorProvider();
        ImageGeneratorRegistry.instance.registerAll([provider]);

        final installation = await sdTurbo().install();

        expect(FlutterEdgeAi.hasActiveImageGenerator(), isTrue);
        expect(FlutterEdgeAi.activeImageGeneratorSpec?.name, 'sd_turbo');
        final generator = await FlutterEdgeAi.getActiveImageGenerator();
        final built = provider.built.single;
        expect(built.files.installationId, installation.installationId);
        expect(built.files.files, ['sd_turbo.gguf', 'taesd.gguf']);
        for (final f in built.files.files) {
          expect(File(built.files.path(f)).existsSync(), isTrue);
        }
        expect([for (final f in built.spec.files) f.role], [checkpoint, null]);
        expect(await FlutterEdgeAi.getActiveImageGenerator(), same(generator));
        final [listed] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.imageGen,
        );
        expect(listed.installationId, installation.installationId);
        expect(listed.isActive, isTrue);
      });

      test('with no provider nothing is downloaded', () async {
        _FixtureDownloadService.downloaded.clear();
        await expectLater(
          sdTurbo().install(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('initialize(imageGenerators:'),
            ),
          ),
        );
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(claims: false),
        ]);
        await expectLater(sdTurbo().install(), throwsStateError);
        expect(_FixtureDownloadService.downloaded, isEmpty);
        expect(FlutterEdgeAi.hasActiveImageGenerator(), isFalse);
      });

      test('a builder with no file, or one file twice, is refused', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        await expectLater(
          FlutterEdgeAi.installImageGenerator().install(),
          throwsStateError,
        );
        expect(
          () => FlutterEdgeAi.installImageGenerator()
              .fromNetwork(checkpointUrl)
              .fromNetwork('https://example.com/other/sd_turbo.gguf'),
          throwsArgumentError,
        );
      });

      test('another size is refused before it is made active', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        await expectLater(
          sdTurbo(size: _fixtureBytes.length + 1).install(),
          throwsA(isA<ModelValidationException>()),
        );
        expect(FlutterEdgeAi.hasActiveImageGenerator(), isFalse);
      });

      test('uninstalling the active generator closes it first', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        await sdTurbo().install();
        final generator = await FlutterEdgeAi.getActiveImageGenerator();

        await FlutterEdgeAi.uninstallImageGenerator();

        expect(generator.isClosed, isTrue);
        expect(FlutterEdgeAi.hasActiveImageGenerator(), isFalse);
        expect(
          await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.imageGen,
          ),
          isEmpty,
        );
      });

      test('another preferredBackend closes the cached generator and builds '
          'another', () async {
        final provider = _FakeImageGeneratorProvider();
        ImageGeneratorRegistry.instance.registerAll([provider]);
        await sdTurbo().install();
        final cpu = await FlutterEdgeAi.getActiveImageGenerator(
          preferredBackend: PreferredBackend.cpu,
        );

        final gpu = await FlutterEdgeAi.getActiveImageGenerator(
          preferredBackend: PreferredBackend.gpu,
        );

        expect(cpu.isClosed, isTrue);
        expect(gpu, isNot(same(cpu)));
        expect(
          provider.built.last.config.preferredBackend,
          PreferredBackend.gpu,
        );
      });

      test('a variant listing a file twice is refused and leaves the builder '
          'as it was', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        final builder = FlutterEdgeAi.installImageGenerator().fromNetwork(
          'https://example.com/image/own.gguf',
        );
        expect(
          () => builder.fromCatalog(
            fixtures.TestImageGen(size: _fixtureBytes.length, twice: true),
          ),
          throwsArgumentError,
        );
        final installed = await builder.install();
        expect(
          [for (final f in installed.spec.files) f.filename],
          ['own.gguf'],
        );
        expect(installed.spec.variantId, isNull);
      });

      test(
        'the same model from another source replaces the first, new first',
        () async {
          ImageGeneratorRegistry.instance.registerAll([
            _FakeImageGeneratorProvider(),
          ]);
          final first = await sdTurbo().install();
          final firstPaths = await FlutterEdgeAiPlugin.instance.modelManager
              .getModelFilePaths(first.spec);
          final second = await FlutterEdgeAi.installImageGenerator()
              .fromNetwork('https://example.com/mirror/sd_turbo.gguf')
              .fromNetwork('https://example.com/mirror/taesd.gguf')
              .install();

          expect(second.installationId, isNot(first.installationId));
          for (final path in firstPaths!.values) {
            expect(File(path).existsSync(), isFalse, reason: path);
          }
          expect(
            await FlutterEdgeAi.listInstallations(
              type: ModelManagementType.imageGen,
            ),
            hasLength(1),
          );
        },
      );

      test(
        'other defaults close the cached generator and build another ',
        () async {
          final provider = _FakeImageGeneratorProvider();
          ImageGeneratorRegistry.instance.registerAll([provider]);
          await sdTurbo().install();
          final one = await FlutterEdgeAi.getActiveImageGenerator(
            defaults: const ImageGenConfig(steps: 1),
          );
          expect(
            await FlutterEdgeAi.getActiveImageGenerator(
              defaults: const ImageGenConfig(steps: 1),
            ),
            same(one),
          );

          final four = await FlutterEdgeAi.getActiveImageGenerator(
            defaults: const ImageGenConfig(steps: 4),
          );

          expect(one.isClosed, isTrue);
          expect(four, isNot(same(one)));
        },
      );

      test('a second installation is made active by its id, replacing the '
          'cached generator', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        final first = await sdTurbo().install();
        final second = await FlutterEdgeAi.installImageGenerator()
            .fromNetwork('https://example.com/sd/sd15.gguf')
            .install(activate: false);
        final generator = await FlutterEdgeAi.getActiveImageGenerator();

        await FlutterEdgeAi.activateImageGenerator(second.installationId);
        final next = await FlutterEdgeAi.getActiveImageGenerator();

        expect(FlutterEdgeAi.activeImageGeneratorSpec?.name, 'sd15');
        expect(next, isNot(same(generator)));
        expect(generator.isClosed, isTrue);
        expect(first.installationId, isNot(second.installationId));
      });

      Future<_FakeImageGeneratorProvider> restart() async {
        _resetRegistries();
        await ServiceRegistry.initialize(
          downloadService: _FixtureDownloadService(_fixtureBytes),
        );
        final provider = _FakeImageGeneratorProvider();
        ImageGeneratorRegistry.instance.registerAll([provider]);
        FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        return provider;
      }

      test('the active installation is restored at the next start, with its '
          'files\' roles', () async {
        ImageGeneratorRegistry.instance.registerAll([
          _FakeImageGeneratorProvider(),
        ]);
        await sdTurbo().install();

        final provider = await restart();

        expect(FlutterEdgeAi.activeImageGeneratorSpec?.name, 'sd_turbo');
        await FlutterEdgeAi.getActiveImageGenerator();
        final built = provider.built.single;
        expect([for (final f in built.spec.files) f.role], [checkpoint, null]);
      });

      test(
        'fromFile reads the app\'s files in place, by their install '
        'records, as the other roles do, and is restored with its roles',
        () async {
          final provider = _FakeImageGeneratorProvider();
          ImageGeneratorRegistry.instance.registerAll([provider]);
          File pick(String name) => File('${documents.path}/picked/$name')
            ..createSync(recursive: true)
            ..writeAsBytesSync(_fixtureBytes);
          final model = pick('sd15.gguf');
          final vae = pick('sd15_vae.gguf');

          await FlutterEdgeAi.installImageGenerator()
              .fromFile(model.path, role: checkpoint)
              .fromFile(vae.path, role: const ModelFileRole('vae'))
              .install();
          await FlutterEdgeAi.getActiveImageGenerator();

          expect(provider.built.single.files.path('sd15.gguf'), model.path);
          expect(provider.built.single.files.path('sd15_vae.gguf'), vae.path);
          expect(
            await ServiceRegistry.instance.modelRepository.loadModel(
              'sd15_vae.gguf',
            ),
            isA<repo.ModelInfo>().having(
              (r) => r.type,
              'type',
              repo.ModelType.imageGen,
            ),
          );

          final restarted = await restart();
          await FlutterEdgeAi.getActiveImageGenerator();
          final built = restarted.built.single;
          expect(built.files.path('sd15_vae.gguf'), vae.path);
          expect(
            [for (final f in built.spec.files) f.role],
            [checkpoint, const ModelFileRole('vae')],
          );
        },
      );

      group('fromCatalog', () {
        fixtures.TestImageGen variant() =>
            fixtures.TestImageGen(size: _fixtureBytes.length);

        test('installs every file under its name, role and size, pinned to '
            'its catalog\'s provider, which builds it', () async {
          final other = _FakeImageGeneratorProvider(priority: 10);
          final own = _CatalogImageGeneratorProvider([variant()]);
          ImageGeneratorRegistry.instance.registerAll([other, own]);

          final installation = await FlutterEdgeAi.installImageGenerator()
              .fromCatalog(variant())
              .install();

          final spec = installation.spec;
          expect(
            [for (final f in spec.files) f.filename],
            ['sd_tiny.gguf', 'taesd_tiny.gguf'],
          );
          expect([for (final f in spec.files) f.role], [checkpoint, null]);
          expect(spec.variantId, 'tiny-image/q8');
          final [listed] = await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.imageGen,
          );
          expect(listed.catalogVariant, 'tiny-image/q8');
          await FlutterEdgeAi.getActiveImageGenerator(
            defaults: variant().generationDefaults,
          );
          expect(own.built, hasLength(1));
          expect(other.built, isEmpty);
          expect(
            FlutterEdgeAi.catalog.variantById('tiny-image/q8'),
            isA<ImageGenVariant>(),
          );
        });

        test('without its catalog\'s provider, or with a variant that does not '
            'run here, nothing is downloaded', () async {
          _FixtureDownloadService.downloaded.clear();
          ImageGeneratorRegistry.instance.registerAll([
            _FakeImageGeneratorProvider(),
          ]);
          await expectLater(
            FlutterEdgeAi.installImageGenerator()
                .fromCatalog(variant())
                .install(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains(fixtures.catalogName),
              ),
            ),
          );
          ImageGeneratorRegistry.instance
            ..reset()
            ..registerAll([
              _FakeImageGeneratorProvider(),
              _CatalogImageGeneratorProvider([variant()], claims: false),
            ]);
          await expectLater(
            FlutterEdgeAi.installImageGenerator()
                .fromCatalog(variant())
                .install(),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('is registered but declines this model'),
              ),
            ),
          );
          expect(
            () => FlutterEdgeAi.installImageGenerator().fromCatalog(
              fixtures.TestImageGen(
                size: _fixtureBytes.length,
                backendsHere: const {},
              ),
            ),
            throwsUnsupportedError,
          );
          expect(_FixtureDownloadService.downloaded, isEmpty);
        });

        test('a catalog build is never mixed with other files, either way; '
            'the builder stays as it was', () async {
          final mixedAfter = FlutterEdgeAi.installImageGenerator().fromNetwork(
            'https://example.com/image/own.gguf',
          );
          expect(
            () => mixedAfter.fromCatalog(variant()),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('use a new builder'),
              ),
            ),
          );
          final mixedBefore = FlutterEdgeAi.installImageGenerator().fromCatalog(
            variant(),
          );
          // The mixing is said first, before the other call's own checks.
          expect(
            () => mixedBefore.fromNetwork(
              'https://example.com/image/own.gguf',
              expectedSize: -1,
            ),
            throwsStateError,
          );
          expect(
            () => mixedBefore.fromNetwork('https://example.com/image/own.gguf'),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('use a new builder'),
              ),
            ),
          );
          ImageGeneratorRegistry.instance.registerAll([
            _CatalogImageGeneratorProvider([variant()]),
          ]);
          final installed = await mixedBefore.install();
          expect(installed.spec.variantId, variant().id);
        });

        test('one file name twice, case aside, is refused', () {
          expect(
            () => FlutterEdgeAi.installImageGenerator()
                .fromNetwork('https://example.com/a/Model.gguf')
                .fromNetwork('https://example.com/b/model.gguf'),
            throwsArgumentError,
          );
        });

        test('a catalog install of the files an app installed closes the '
            'generator another provider built from them', () async {
          final other = _FakeImageGeneratorProvider(priority: 10);
          final own = _CatalogImageGeneratorProvider([variant()]);
          ImageGeneratorRegistry.instance.registerAll([other, own]);
          final builder = FlutterEdgeAi.installImageGenerator();
          for (final f in variant().files) {
            builder.fromNetwork(
              f.url,
              filename: f.installFilename,
              role: variant().roleOf(f),
            );
          }
          await builder.install();
          final before = await FlutterEdgeAi.getActiveImageGenerator();
          expect(other.built, hasLength(1));

          await FlutterEdgeAi.installImageGenerator()
              .fromCatalog(variant())
              .install();

          expect(before.isClosed, isTrue);
          await FlutterEdgeAi.getActiveImageGenerator();
          expect(own.built, hasLength(1));
        });

        test('the active catalog model keeps its variant and catalog at the '
            'next start', () async {
          ImageGeneratorRegistry.instance.registerAll([
            _CatalogImageGeneratorProvider([variant()]),
          ]);
          await FlutterEdgeAi.installImageGenerator()
              .fromCatalog(variant())
              .install();

          _resetRegistries();
          await ServiceRegistry.initialize(
            downloadService: _FixtureDownloadService(_fixtureBytes),
          );
          ImageGeneratorRegistry.instance.registerAll([
            _CatalogImageGeneratorProvider([variant()]),
          ]);
          shell.install();
          await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();

          final restored = FlutterEdgeAi.activeImageGeneratorSpec!;
          expect(restored.variantId, variant().id);
          expect(restored.catalogName, fixtures.catalogName);
        });

        test('another size is refused', () async {
          ImageGeneratorRegistry.instance.registerAll([
            _CatalogImageGeneratorProvider([variant()]),
          ]);
          await expectLater(
            FlutterEdgeAi.installImageGenerator()
                .fromCatalog(
                  fixtures.TestImageGen(size: _fixtureBytes.length + 1),
                )
                .install(),
            throwsA(isA<ModelValidationException>()),
          );
        });
      });
    });
  }

  group('installations by id (PR 6)', () {
    /// Installs a second model of [role] from another source, under other
    /// names (TTS: another voice type): its result's installationId.
    Future<String> installSecond(
      _Role role, {
      bool activate = true,
    }) async => switch (role) {
      _Role.embedder =>
        (await FlutterEdgeAi.installEmbedder()
                .modelFromNetwork('https://example.com/pr6/second.tflite')
                .tokenizerFromNetwork('https://example.com/pr6/second.json')
                .install(activate: activate))
            .installationId,
      _Role.stt =>
        (await FlutterEdgeAi.installStt()
                .modelFromNetwork('https://example.com/pr6/second_stt.tflite')
                .tokenizerFromNetwork('https://example.com/pr6/second_stt.json')
                .ofType(SttModelType.moonshine)
                .install(activate: activate))
            .installationId,
      _Role.tts =>
        (await FlutterEdgeAi.installTts()
                .fromNetwork('https://example.com/pr6/inflect/')
                .ofType(TtsModelType.inflect)
                .install(activate: activate))
            .installationId,
    };

    ModelManagementType typeOf(_Role role) => switch (role) {
      _Role.embedder => ModelManagementType.embedding,
      _Role.stt => ModelManagementType.stt,
      _Role.tts => ModelManagementType.tts,
    };

    Future<void> activateById(_Role role, String id) => switch (role) {
      _Role.embedder => FlutterEdgeAi.activateEmbedder(id),
      _Role.stt => FlutterEdgeAi.activateStt(id),
      _Role.tts => FlutterEdgeAi.activateTts(id),
    };

    Future<void> uninstallById(_Role role, String id) => switch (role) {
      _Role.embedder => FlutterEdgeAi.uninstallEmbedder(id),
      _Role.stt => FlutterEdgeAi.uninstallStt(id),
      _Role.tts => FlutterEdgeAi.uninstallTts(id),
    };

    for (final role in _Role.values) {
      test('${role.name}: install(activate: false) leaves the active model; '
          'its id lists it, makes it active, and uninstalls it', () async {
        await role.register();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await role.install();
        final first = role.active(manager)!;

        final secondId = await installSecond(role, activate: false);

        expect(role.active(manager)?.name, first.name);
        final listed = await FlutterEdgeAi.listInstallations(
          type: typeOf(role),
        );
        expect(listed, hasLength(2));
        final second = listed.singleWhere((i) => i.installationId == secondId);
        final firstInfo = listed.singleWhere(
          (i) => i.installationId != secondId,
        );
        expect((firstInfo.isActive, second.isActive), (true, false));
        expect(second.state, InstallationState.installed);
        expect(second.role, typeOf(role));
        expect(second.files, isNotEmpty);
        expect(second.sizeBytes, greaterThan(0));

        await activateById(role, secondId);

        expect(role.active(manager)?.name, isNot(first.name));
        expect(
          [
            for (final i in await FlutterEdgeAi.listInstallations(
              type: typeOf(role),
            ))
              if (i.isActive) i.installationId,
          ],
          [secondId],
        );

        // The first, no longer active, goes whole; the active one stays.
        await uninstallById(role, firstInfo.installationId);
        expect(
          [
            for (final i in await FlutterEdgeAi.listInstallations(
              type: typeOf(role),
            ))
              i.installationId,
          ],
          [secondId],
        );
        expect(role.active(manager), isNotNull);

        // The active one goes as the call without an id removes it.
        await uninstallById(role, secondId);
        expect(role.active(manager), isNull);
        expect(
          await FlutterEdgeAi.listInstallations(type: typeOf(role)),
          isEmpty,
        );
      });

      test('${role.name}: an unknown id, or another kind\'s, is an '
          'ArgumentError', () async {
        await role.register();
        await role.install();
        final [own] = await FlutterEdgeAi.listInstallations(type: typeOf(role));
        final other = _Role.values.firstWhere((r) => r != role);

        await expectLater(
          activateById(role, 'embedding:0000000000000000'),
          throwsArgumentError,
        );
        await expectLater(
          activateById(other, own.installationId),
          throwsArgumentError,
        );
        await expectLater(
          uninstallById(other, own.installationId),
          throwsArgumentError,
        );
        await expectLater(
          FlutterEdgeAi.uninstallModel(own.installationId),
          throwsArgumentError,
        );
      });
    }

    for (final role in _Role.values) {
      test('${role.name}: the model the cache still holds from an '
          'installation made inactive by an activation is closed before its '
          'uninstall by id deletes its files', () async {
        await role.register();
        await role.install();
        final [first] = await FlutterEdgeAi.listInstallations(
          type: typeOf(role),
        );
        final loaded = await role.getActive();
        final secondId = await installSecond(role, activate: false);
        await activateById(role, secondId);

        await uninstallById(role, first.installationId);

        expect(role.isClosed(loaded), isTrue);
      });
    }

    test('stt: an activation of an installation that completes while its '
        'uninstall by id closes its model wins: nothing is deleted', () async {
      await _Role.stt.register();
      await _installStt();
      final [first] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.stt,
      );
      final loaded =
          await FlutterEdgeAi.getActiveStt() as _FakeSpeechRecognizer;
      await installSecond(_Role.stt);
      // The close the uninstall waits for makes the first active again.
      loaded.onClose = () => FlutterEdgeAi.activateStt(first.installationId);

      await expectLater(
        FlutterEdgeAi.uninstallStt(first.installationId),
        throwsStateError,
      );

      final listed = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.stt,
      );
      expect(
        listed
            .singleWhere((i) => i.installationId == first.installationId)
            .isActive,
        isTrue,
      );
    });

    test('stt: a reinstall of an installation that completes while its '
        'uninstall by id closes its model wins: nothing is deleted', () async {
      await _Role.stt.register();
      await _installStt();
      final [first] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.stt,
      );
      final loaded =
          await FlutterEdgeAi.getActiveStt() as _FakeSpeechRecognizer;
      await installSecond(_Role.stt);
      // The close the uninstall waits for installs it again.
      // The close the uninstall waits for installs it again: a file gone
      // from the disk is written again, so the revision changes.
      loaded.onClose = () async {
        await File((await installedV2Path(first.files.last))!).delete();
        await FlutterEdgeAi.installStt()
            .modelFromNetwork('https://example.com/b89/stt.tflite')
            .tokenizerFromNetwork('https://example.com/b89/stt_tokenizer.json')
            .ofType(SttModelType.moonshine)
            .install(activate: false);
      };

      await expectLater(
        FlutterEdgeAi.uninstallStt(first.installationId),
        throwsStateError,
      );

      final listed = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.stt,
      );
      expect(
        listed
            .singleWhere((i) => i.installationId == first.installationId)
            .files,
        hasLength(2),
      );
    });

    test('embedder: an installation one uninstallModel of a file trimmed is '
        'listed damaged and not made active', () async {
      await _Role.embedder.register();
      await _installEmbedder();
      final secondId = await installSecond(_Role.embedder, activate: false);
      final second = (await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      )).singleWhere((i) => i.installationId == secondId);
      expect(second.state, InstallationState.installed, reason: 'premise');
      await FlutterEdgeAi.uninstallModel(second.files.last);

      final trimmed = (await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      )).singleWhere((i) => i.installationId == secondId);
      expect(trimmed.state, InstallationState.damaged);
      await expectLater(
        FlutterEdgeAi.activateEmbedder(secondId),
        throwsStateError,
      );
    });

    test('embedder: an installation one uninstallModel of a file trimmed is '
        'still uninstalled by its id', () async {
      await _Role.embedder.register();
      await _installEmbedder();
      final secondId = await installSecond(_Role.embedder, activate: false);
      final second = (await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      )).singleWhere((i) => i.installationId == secondId);
      expect(second.files, hasLength(2), reason: 'the premise');
      await FlutterEdgeAi.uninstallModel(second.files.last);

      await FlutterEdgeAi.uninstallEmbedder(secondId);

      expect([
        for (final i in await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        ))
          i.installationId,
      ], isNot(contains(secondId)));
    });

    test('an uninstall by id racing an activation of that installation '
        'never removes another installation', () async {
      await _Role.embedder.register();
      for (var turn = 0; turn < 120; turn += 3) {
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/f1/a$turn.tflite')
            .tokenizerFromNetwork('https://example.com/f1/a$turn.json')
            .install();
        final aId = (await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        )).singleWhere((i) => i.isActive).installationId;
        final bId = await installSecond(_Role.embedder, activate: false);

        final activation = FlutterEdgeAi.activateEmbedder(bId)
            .then((_) {}, onError: (_) {});
        for (var i = 0; i < turn; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        await FlutterEdgeAi.uninstallEmbedder(bId)
            .then((_) {}, onError: (_) {});
        await activation;

        expect(
          [
            for (final i in await FlutterEdgeAi.listInstallations(
              type: ModelManagementType.embedding,
            ))
              i.installationId,
          ],
          contains(aId),
          reason: 'turn $turn',
        );
        for (final i in await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        )) {
          await FlutterEdgeAi.uninstallEmbedder(i.installationId);
        }
      }
    });

    test('the active installation whose spec cannot be rebuilt is '
        'uninstalled by its id as the active one: no identity is left '
        'naming files that are gone', () async {
      await _Role.embedder.register();
      await _installEmbedder();
      final [info] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      );
      // A manifest its spec cannot be rebuilt from (the tokenizer gone
      // from its files, as one trimmed while active would be).
      final store = SharedPreferencesInstallStateStore();
      final key = 'inst_${info.installationId}';
      final json = jsonDecode((await store.read(key))!) as Map<String, Object?>;
      json['files'] = [(json['files']! as List).first];
      await store.put(key, jsonEncode(json));

      await FlutterEdgeAi.uninstallEmbedder(info.installationId);

      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel,
        isNull,
      );
      expect(
        await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        ),
        isEmpty,
      );
    });

    test('the active model made active from an installation\'s own '
        'paths is that installation: its uninstall by id clears it', () async {
      await _Role.embedder.register();
      await _installEmbedder();
      final [info] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      );
      final files = (await ServiceRegistry.instance.v2Storage!
          .filesOfInstallation(info.installationId))!;
      final paths = [for (final name in info.files) files[name]!];
      // The paths core gave for it, installed as the app's own files.
      await FlutterEdgeAi.installEmbedder()
          .modelFromFile(paths.first)
          .tokenizerFromFile(paths.last)
          .install();
      // An identity that names no installation, as one restored by its
      // files' names (C2) does.
      final prefs = await SharedPreferences.getInstance();
      const key = PreferencesKeys.activeEmbeddingIdentityRecord;
      final record = jsonDecode(prefs.getString(key)!) as Map<String, Object?>
        ..remove('installationId');
      await prefs.setString(key, jsonEncode(record));

      await FlutterEdgeAi.uninstallEmbedder(info.installationId);

      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel,
        isNull,
      );
    });

    test(
      'an install result\'s installationId is listed: a fromFile '
      'install of an installation\'s own paths names that installation',
      () async {
        await _Role.embedder.register();
        await _installEmbedder();
        final [info] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        );
        final files = (await ServiceRegistry.instance.v2Storage!
            .filesOfInstallation(info.installationId))!;
        final paths = [for (final name in info.files) files[name]!];

        final result = await FlutterEdgeAi.installEmbedder()
            .modelFromFile(paths.first)
            .tokenizerFromFile(paths.last)
            .install();

        expect(result.installationId, info.installationId);
      },
    );

    test('an install result\'s installationId is the one it installed, '
        'read after the services are gone', () async {
      await _Role.stt.register();
      final result = await FlutterEdgeAi.installStt()
          .modelFromNetwork('https://example.com/f5/stt.tflite')
          .tokenizerFromNetwork('https://example.com/f5/stt.json')
          .ofType(SttModelType.moonshine)
          .install();
      final [info] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.stt,
      );

      ServiceRegistry.reset();

      expect(result.installationId, info.installationId);
    });

    /// Rewrites the stored manifest of [installationId] with [edit].
    Future<void> editManifest(
      String installationId,
      void Function(Map<String, Object?> json) edit,
    ) async {
      final store = SharedPreferencesInstallStateStore();
      final key = 'inst_$installationId';
      final json = jsonDecode((await store.read(key))!) as Map<String, Object?>;
      edit(json);
      await store.put(key, jsonEncode(json));
    }

    test('a manifest whose spec cannot be rebuilt for another reason '
        'than a missing file is listed as it is, said once, and its '
        'activation names the reason', () async {
      await _Role.embedder.register();
      final id = await installSecond(_Role.embedder, activate: false);
      // A shape this release cannot read back: the model's path a number.
      await editManifest(id, (json) {
        (json['identity']! as Map<String, Object?>)['model'] = 5;
      });

      final printed = <String>[];
      final listed = await runZoned(
        () => FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );

      expect(
        listed.singleWhere((i) => i.installationId == id).state,
        InstallationState.installed,
      );
      expect(printed.where((l) => l.contains(id)), hasLength(1));
      await expectLater(
        FlutterEdgeAi.activateEmbedder(id),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('names no file'), isNot(contains('damaged'))),
          ),
        ),
      );
    });

    test('a voice one uninstallModel of a file trimmed is listed '
        'damaged', () async {
      await _Role.tts.register();
      // A voice an earlier test left active.
      await FlutterEdgeAi.clearActiveTtsIdentity();
      final id = await installSecond(_Role.tts, activate: false);
      final voice = (await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.tts,
      )).singleWhere((i) => i.installationId == id);
      await FlutterEdgeAi.uninstallModel(voice.files.last);

      final trimmed = (await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.tts,
      )).singleWhere((i) => i.installationId == id);
      expect(trimmed.state, InstallationState.damaged);
    });

    test('an id whose manifest is a later release\'s or cannot be read '
        'is refused with that reason, not as unknown', () async {
      await _Role.embedder.register();
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final store = SharedPreferencesInstallStateStore();
      const foreign = 'embedding:00000000000000f1';
      const corrupt = 'embedding:00000000000000c2';
      await store.put(
        'inst_$foreign',
        jsonEncode({
          'schema': 2,
          'installationId': foreign,
          'role': 'embedding',
          'files': <Object>[],
        }),
      );
      await store.put('inst_$corrupt', '{not json');

      for (final call in [
        () => FlutterEdgeAi.activateEmbedder(foreign),
        () => FlutterEdgeAi.uninstallEmbedder(foreign),
      ]) {
        await expectLater(call(), throwsA(isA<ModelStorageException>()));
      }
      for (final call in [
        () => FlutterEdgeAi.activateEmbedder(corrupt),
        () => FlutterEdgeAi.uninstallEmbedder(corrupt),
      ]) {
        await expectLater(
          call(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('cannot be read (not JSON)'),
            ),
          ),
        );
      }
    });

    test('the listing is one snapshot, read in one lane step: it waits '
        'for a step that changes installations', () async {
      await _Role.embedder.register();
      await _installEmbedder();
      final held = Completer<void>();
      final step = ServiceRegistry.instance.lifecycleLane.run(
        () => held.future,
      );
      var listed = false;
      final listing = FlutterEdgeAi.listInstallations().then((list) {
        listed = true;
        return list;
      });
      await pumpEventQueue();
      expect(listed, isFalse);

      held.complete();
      await step;
      expect(await listing, hasLength(1));
    });

    test('inference: an inactive installation the cache still holds a '
        'model of is closed before its uninstall by id', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]);
      addTearDown(EngineRegistry.instance.reset);
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
      final first = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromNetwork('https://example.com/f16/a.task').install();
      final live = await FlutterEdgeAi.getActiveModel();
      // Another made active: the cache still holds the first one's model.
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromNetwork('https://example.com/f16/b.task').install();
      expect(live.isClosed, isFalse, reason: 'premise');

      await FlutterEdgeAi.uninstallModel(first.installationId);

      expect(live.isClosed, isTrue);
    });

    for (final role in [_Role.stt, _Role.tts]) {
      test(
        '${role.name}: install(activate: false) of the active model\'s '
        'names from another source is refused before anything changes',
        () async {
          await role.register();
          await role.clear();
          await role.install();
          final before = await FlutterEdgeAi.listInstallations(
            type: typeOf(role),
          );

          await expectLater(switch (role) {
            _Role.stt =>
              FlutterEdgeAi.installStt()
                  .modelFromNetwork('https://example.com/f16/b89/stt.tflite')
                  .tokenizerFromNetwork(
                    'https://example.com/f16/b89/stt_tokenizer.json',
                  )
                  .ofType(SttModelType.moonshine)
                  .install(activate: false),
            _ =>
              FlutterEdgeAi.installTts()
                  .fromNetwork('https://example.com/f16/b89/matcha/')
                  .ofType(TtsModelType.matcha)
                  .install(activate: false),
          }, throwsStateError);
          expect(
            [
              for (final i in await FlutterEdgeAi.listInstallations(
                type: typeOf(role),
              ))
                i.installationId,
            ],
            [for (final i in before) i.installationId],
          );
        },
      );
    }

    test('the listing is ordered by name, then id; a legacy entry has '
        'its recorded size', () async {
      await useServicesOn28();
      await _Role.embedder.register();
      await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/f16/zeta.tflite')
          .tokenizerFromNetwork('https://example.com/f16/zeta.json')
          .install();
      await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/f16/alpha.tflite')
          .tokenizerFromNetwork('https://example.com/f16/alpha.json')
          .install();

      final listed = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      );

      expect(
        [for (final i in listed) i.displayName],
        [
          ...[for (final i in listed) i.displayName]..sort(),
        ],
      );
      for (final i in listed) {
        expect(i.state, InstallationState.legacy);
        expect(i.sizeBytes, isNonZero, reason: i.displayName);
      }
    });

    test(
      'stt: a reinstall of the active installation that completes '
      'while its uninstall by id closes its model wins: nothing is deleted',
      () async {
        await _Role.stt.register();
        await _installStt();
        final [first] = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.stt,
        );
        final loaded =
            await FlutterEdgeAi.getActiveStt() as _FakeSpeechRecognizer;
        loaded.onClose = () async {
          await File((await installedV2Path(first.files.last))!).delete();
          await _installStt();
        };

        await expectLater(
          FlutterEdgeAi.uninstallStt(first.installationId),
          throwsStateError,
        );

        final listed = await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.stt,
        );
        expect(
          listed
              .singleWhere((i) => i.installationId == first.installationId)
              .files,
          hasLength(2),
        );
      },
    );

    test('stt: an uninstall by id of an inactive installation keeps the '
        'active recognizer another installation built from files of the '
        'same names', () async {
      await _Role.stt.register();
      await FlutterEdgeAi.installStt()
          .modelFromNetwork('https://example.com/f6/a/stt.tflite')
          .tokenizerFromNetwork('https://example.com/f6/a/stt_tokenizer.json')
          .ofType(SttModelType.moonshine)
          .install();
      final [old] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.stt,
      );
      await FlutterEdgeAi.installStt()
          .modelFromNetwork('https://example.com/f6/b/other_stt.tflite')
          .tokenizerFromNetwork('https://example.com/f6/b/stt_tokenizer.json')
          .ofType(SttModelType.moonshine)
          .install();
      final live = await FlutterEdgeAi.getActiveStt() as _FakeSpeechRecognizer;

      await FlutterEdgeAi.uninstallStt(old.installationId);

      expect(live.closeCalls, 0);
    });

    test('inference: an uninstall by id of an inactive installation keeps '
        'the active model another installation built with a LoRA of the '
        'same name', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]);
      addTearDown(EngineRegistry.instance.reset);
      final old =
          await FlutterEdgeAi.installModel(
                modelType: ModelType.gemmaIt,
                fileType: ModelFileType.task,
              )
              .fromNetwork('https://example.com/f6/a/a.task')
              .withLoraFromNetwork('https://example.com/f6/a/adapter.bin')
              .install(activate: false);
      await FlutterEdgeAi.installModel(
            modelType: ModelType.gemmaIt,
            fileType: ModelFileType.task,
          )
          .fromNetwork('https://example.com/f6/b/b.task')
          .withLoraFromNetwork('https://example.com/f6/b/adapter.bin')
          .install();
      final live = await FlutterEdgeAi.getActiveModel();
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);

      await FlutterEdgeAi.uninstallModel(old.installationId);

      expect(live.isClosed, isFalse);
    });

    test('a built-in model an earlier release made active is no '
        'installation: not listed (F11, Sasha 2026-12-10)', () async {
      // It cannot be uninstalled: the next test starts with none active.
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
      // What an earlier release left: the active identity, no installation.
      await activateInstalledModel(
        FlutterEdgeAiPlugin.instance.modelManager,
        InferenceModelSpec(
          name: 'gemini-nano',
          modelSource: ModelSource.bundled('gemini-nano'),
          modelType: ModelType.general,
          fileType: ModelFileType.builtIn,
        ),
      );

      expect(await FlutterEdgeAi.listInstallations(), isEmpty);
    });

    test('embedder: install(activate: false) over the active model\'s names '
        'from another source is refused before anything changes', () async {
      await _Role.embedder.register();
      await _installEmbedder();

      await expectLater(
        FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/elsewhere/embedder.tflite')
            .tokenizerFromNetwork(
              'https://example.com/elsewhere/tokenizer.json',
            )
            .install(activate: false),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('install(activate: false) would replace'),
          ),
        ),
      );
    });

    test('tts on the 2.8 path: install(activate: false) of the active '
        'voice\'s type is refused, and the voice stays active', () async {
      await useServicesOn28();
      await _Role.tts.register();
      await _installTts();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      final voice = manager.activeTtsModel!;

      // A voice of one type has the type's file names: refused before
      // anything changes.
      await expectLater(
        FlutterEdgeAi.installTts()
            .fromNetwork('https://example.com/pr6/other_matcha/')
            .ofType(TtsModelType.matcha)
            .install(activate: false),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('install(activate: false) would replace'),
          ),
        ),
      );

      expect(manager.activeTtsModel?.name, voice.name);
    });

    test('inference: installModel() takes its types from fromCatalog, '
        'refuses other ones, and needs a modelType elsewhere', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_CatalogEngine(fixtures.catalogName)]);
      addTearDown(EngineRegistry.instance.reset);
      final variant = fixtures.TestLlm('generic');

      final installation = await FlutterEdgeAi.installModel()
          .fromCatalog(variant)
          .install(activate: false);

      expect(installation.modelType, variant.modelType);
      expect(installation.fileType, variant.fileType);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      await FlutterEdgeAi.activateModel(installation.installationId);
      expect(FlutterEdgeAi.activeModelSpec?.name, installation.modelId);

      expect(
        () =>
            FlutterEdgeAi.installModel(fileType: ModelFileType.binary)
                .fromCatalog(variant),
        throwsArgumentError,
      );
      await expectLater(
        FlutterEdgeAi.installModel()
            .fromNetwork('https://example.com/pr6/llm.task')
            .install(),
        throwsStateError,
      );

      await FlutterEdgeAi.uninstallModel(installation.installationId);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      expect(
        await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.inference,
        ),
        isEmpty,
      );
    });

    test('a native built-in model on the 2.8 path keeps an installationId: '
        'only the web has none', () async {
      await useServicesOn28();
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled('nano').install(activate: false);

      expect(installation.installationId, isNotEmpty);
    });

    test(
      'an uninstall by a legacy id leaves a record of its name installed '
      'again from another source since it was found (#975 panel F14)',
      () async {
        _resetRegistries();
        ServiceRegistry.debugInstallStorageV2 = false;
        addTearDown(() => ServiceRegistry.debugInstallStorageV2 = true);
        final records = _SwappingRepository();
        await ServiceRegistry.initialize(
          downloadService: _FixtureDownloadService(_fixtureBytes),
          modelRepository: records,
        );
        await _Role.embedder.register();
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://example.com/f14/embedder.tflite')
            .tokenizerFromNetwork('https://example.com/f14/tokenizer.json')
            .install();
        final tokenizer = (await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        )).singleWhere((i) => i.files.single.contains("tokenizer"));
        await FlutterEdgeAi.clearActiveEmbeddingIdentity();
        // Installed again from another source between the uninstall's lookup
        // of the id and its load of the record.
        records.swap = tokenizer.files.single;

        await expectLater(
          FlutterEdgeAi.uninstallEmbedder(tokenizer.installationId),
          throwsStateError,
        );
        expect(
          (await records.loadModel(tokenizer.files.single))?.source,
          ModelSource.network('https://example.com/other/tokenizer.json'),
        );
      },
    );

    test('a model with no installation (the 2.8 path) is one legacy entry '
        'per file: listed and uninstalled by its id, not made active by '
        'it', () async {
      await useServicesOn28();
      await _Role.embedder.register();
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/b89/embedder.tflite')
          .tokenizerFromNetwork('https://example.com/b89/tokenizer.json')
          .install();

      final listed = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.embedding,
      );
      expect(listed.map((i) => i.state).toSet(), {InstallationState.legacy});
      expect(listed.map((i) => i.files.single).toSet(), {
        'embedder.tflite',
        'embedder__tokenizer.json',
      });
      final main = listed.singleWhere(
        (i) => i.files.single == 'embedder.tflite',
      );
      expect(main.installationId, installation.installationId);
      expect(main.isActive, isTrue);

      await expectLater(
        FlutterEdgeAi.activateEmbedder(main.installationId),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('install()'),
          ),
        ),
      );

      // One entry is one file, active or not (#975 panel F4): the active
      // model's file is refused, as uninstallModel(file) refuses it, and
      // its other file stays.
      await expectLater(
        FlutterEdgeAi.uninstallEmbedder(main.installationId),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('uninstallEmbedder()'),
          ),
        ),
      );
      expect(
        await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.embedding,
        ),
        hasLength(2),
      );
      await FlutterEdgeAi.uninstallEmbedder();
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel,
        isNull,
      );
    });

    test('an install with the replace policy removes the other built-in '
        'installations of its role too (design 9.3)', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]);
      addTearDown(EngineRegistry.instance.reset);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled('gemini-nano').install(activate: false);

      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
      // No downloader in a host test.
      manager.debugCleanupTasksOfType = (_, _) async {};
      addTearDown(() => manager.debugCleanupTasksOfType = null);
      await manager.ensureModelReadyFromSpec(
        InferenceModelSpec(
          name: 'llm',
          modelSource: ModelSource.network('https://example.com/pr6/llm.task'),
          modelType: ModelType.gemmaIt,
          replacePolicy: ModelReplacePolicy.replace,
        ),
      );

      expect(
        [
          for (final i in await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.inference,
          ))
            i.displayName,
        ],
        ['llm'],
      );
    });

    test('the replace policy\'s cleanup keeps the active built-in '
        'model\'s installation: a failed install leaves it', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]);
      addTearDown(EngineRegistry.instance.reset);
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled('gemini-nano').install();

      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
      manager.debugCleanupTasksOfType = (_, _) async {};
      addTearDown(() => manager.debugCleanupTasksOfType = null);
      await expectLater(
        manager.ensureModelReadyFromSpec(
          InferenceModelSpec(
            name: 'llm',
            // The 2.8 path, which cleans up before it installs: a
            // bundled resource a macOS host does not have fails after.
            modelSource: ModelSource.bundled('llm.task'),
            modelType: ModelType.gemmaIt,
            replacePolicy: ModelReplacePolicy.replace,
          ),
        ),
        throwsA(anything),
      );

      expect(
        [
          for (final i in await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.inference,
          ))
            i.displayName,
        ],
        ['gemini-nano'],
      );
    });

    test('activating by id an installation of the active model\'s '
        'slot (its file under another model type) replaces it, as its '
        'install would', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]);
      addTearDown(EngineRegistry.instance.reset);
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
      const url = 'https://example.com/f11/llm.task';
      final first = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromNetwork(url).install();
      final second = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.task,
      ).fromNetwork(url).install(activate: false);
      expect(
        second.installationId,
        isNot(first.installationId),
        reason: 'premise',
      );

      await FlutterEdgeAi.activateModel(second.installationId);

      expect(
        [
          for (final i in await FlutterEdgeAi.listInstallations(
            type: ModelManagementType.inference,
          ))
            i.installationId,
        ],
        [second.installationId],
      );
    });

    test('an uninstall by id of an inactive installation of the active '
        'model\'s file under another model type keeps the active model '
        'open (#975 delta M1)', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]);
      addTearDown(EngineRegistry.instance.reset);
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
      const url = 'https://example.com/m1/llm.task';
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromNetwork(url).install();
      final live = await FlutterEdgeAi.getActiveModel();
      final second = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.task,
      ).fromNetwork(url).install(activate: false);

      await FlutterEdgeAi.uninstallModel(second.installationId);

      expect(live.isClosed, isFalse);
    });

    test('an activation by id whose installation is uninstalled before its '
        'lane step activates nothing', () async {
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled('gemini-nano').install(activate: false);
      // The restore waits for the lane: done before it is held.
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final before = FlutterEdgeAi.activeModelSpec?.name;
      final held = Completer<void>();
      final step = ServiceRegistry.instance.lifecycleLane.run(
        () => held.future,
      );
      final activation = FlutterEdgeAi.activateModel(
        installation.installationId,
      ).then((_) => 'ok', onError: (Object e) => '$e');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // What an uninstall that took the lane first leaves.
      await SharedPreferencesInstallStateStore().remove(
        'inst_${installation.installationId}',
      );

      held.complete();
      await step;

      expect(await activation, contains('Bad state'));
      expect(FlutterEdgeAi.activeModelSpec?.name, before);
      expect(before, isNot('gemini-nano'), reason: 'the premise');
    });

    test('a built-in catalog variant\'s installation is pinned to its '
        'catalog', () async {
      EngineRegistry.instance
        ..reset()
        ..registerAll([_CatalogEngine(fixtures.catalogName)]);
      addTearDown(EngineRegistry.instance.reset);
      final variant = fixtures.TestLlm(
        'os',
        modelId: 'nano',
        fileType: ModelFileType.builtIn,
        noFile: true,
      );

      await FlutterEdgeAi.installModel()
          .fromCatalog(variant)
          .install(activate: false);

      final [info] = await FlutterEdgeAi.listInstallations();
      expect(info.catalogVariant, variant.id);
      expect(info.files, isEmpty);
    });

    test('a catalog install that pins the active built-in model closes the '
        'model another engine built; the next is built by its catalog\'s '
        'engine', () async {
      final own = _CatalogEngine(fixtures.catalogName);
      final other = _CatalogEngine('other_catalog');
      EngineRegistry.instance
        ..reset()
        ..registerAll([other, own]);
      addTearDown(EngineRegistry.instance.reset);
      addTearDown(() => FlutterEdgeAi.uninstallModel('nano'));
      final variant = fixtures.TestLlm(
        'os',
        modelId: 'nano',
        fileType: ModelFileType.builtIn,
        noFile: true,
      );
      // The app's own install of the same built-in model: no pin.
      await FlutterEdgeAi.installModel(
        modelType: variant.modelType,
        fileType: ModelFileType.builtIn,
      ).fromBundled('nano').install();
      await FlutterEdgeAi.getActiveModel();
      expect((own.built.length, other.built.length), (0, 1));

      await FlutterEdgeAi.installModel().fromCatalog(variant).install();
      await FlutterEdgeAi.getActiveModel();

      expect(other.built.single.isClosed, isTrue);
      expect((own.built.length, other.built.length), (1, 1));
    });

    test('a catalog install of a built-in model a later release\'s '
        'installation holds pins nothing and keeps the model built', () async {
      final own = _CatalogEngine(fixtures.catalogName);
      final other = _CatalogEngine('other_catalog');
      EngineRegistry.instance
        ..reset()
        ..registerAll([other, own]);
      addTearDown(EngineRegistry.instance.reset);
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);
      final variant = fixtures.TestLlm(
        'os',
        modelId: 'nano',
        fileType: ModelFileType.builtIn,
        noFile: true,
      );
      final installation = await FlutterEdgeAi.installModel(
        modelType: variant.modelType,
        fileType: ModelFileType.builtIn,
      ).fromBundled('nano').install();
      await FlutterEdgeAi.getActiveModel();
      // What a later release leaves at its id.
      final id = installation.installationId;
      await SharedPreferencesInstallStateStore().put(
        'inst_$id',
        jsonEncode({
          'schema': 2,
          'installationId': id,
          'role': 'inference',
          'displayName': 'nano',
          'state': 'installed',
          'rev': 1,
          'identity': {
            'family': variant.modelType.name,
            'fileType': 'builtIn',
            'fileless': {'kind': 'builtIn', 'carrier': 'nano'},
          },
          'installedAt': '2026-12-01T08:00:00.000Z',
          'files': <Object>[],
        }),
      );

      await FlutterEdgeAi.installModel().fromCatalog(variant).install();
      await FlutterEdgeAi.getActiveModel();

      expect(other.built.single.isClosed, isFalse);
      expect((own.built.length, other.built.length), (0, 1));
    });

    test('a built-in OS model is listed with no file, and uninstalled by its '
        'id', () async {
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled('gemini-nano').install();

      final [info] = await FlutterEdgeAi.listInstallations();
      expect(info.installationId, installation.installationId);
      expect(info.files, isEmpty);
      expect(info.sizeBytes, isNull);
      expect(info.isActive, isTrue);

      await FlutterEdgeAi.uninstallModel(installation.installationId);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      expect(await FlutterEdgeAi.listInstallations(), isEmpty);
    });
  });
}

/// A role whose active model uninstallModel must not take a file from.
enum _Role {
  embedder('embedding', 'FlutterEdgeAi.uninstallEmbedder()'),
  stt('speech-to-text', 'FlutterEdgeAi.uninstallStt()'),
  tts('text-to-speech', 'FlutterEdgeAi.uninstallTts()');

  const _Role(this.kind, this.call);

  /// The model's kind, as the refusal names it.
  final String kind;

  /// The call the refusal points to.
  final String call;

  Future<void> register() async => switch (this) {
    _Role.embedder => EmbeddingRegistry.instance.registerAll([
      _FakeEmbeddingBackend(),
    ]),
    _Role.stt => SttRegistry.instance.registerAll([_FakeSttBackend()]),
    _Role.tts => TtsRegistry.instance.registerAll([_FakeTtsBackend()]),
  };

  Future<void> install() => switch (this) {
    _Role.embedder => _installEmbedder(),
    _Role.stt => _installStt(),
    _Role.tts => _installTts(),
  };

  Future<Object> getActive() async => switch (this) {
    _Role.embedder => await FlutterEdgeAi.getActiveEmbedder(),
    _Role.stt => await FlutterEdgeAi.getActiveStt(),
    _Role.tts => await FlutterEdgeAi.getActiveTts(),
  };

  /// Installs another model of this role, which becomes the active one.
  Future<void> installOther() => switch (this) {
    _Role.embedder =>
      FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/b89/other.tflite')
          .tokenizerFromNetwork('https://example.com/b89/other.json')
          .install(),
    _Role.stt =>
      FlutterEdgeAi.installStt()
          .modelFromNetwork('https://example.com/b89/other_stt.tflite')
          .tokenizerFromNetwork('https://example.com/b89/other_stt.json')
          .ofType(SttModelType.moonshine)
          .install(),
    // Another type: two bundles of one type share their file names.
    _Role.tts =>
      FlutterEdgeAi.installTts()
          .fromNetwork('https://example.com/b89/inflect/')
          .ofType(TtsModelType.inflect)
          .install(),
  };

  Future<void> clear() => switch (this) {
    _Role.embedder => FlutterEdgeAi.clearActiveEmbeddingIdentity(),
    _Role.stt => FlutterEdgeAi.clearActiveSttIdentity(),
    _Role.tts => FlutterEdgeAi.clearActiveTtsIdentity(),
  };

  bool isClosed(Object model) => switch (model) {
    EmbeddingModel() => model.isClosed,
    _FakeSpeechRecognizer() => model.closeCalls > 0,
    _FakeSpeechSynthesizer() => model.closeCalls > 0,
    _ => throw StateError('not a fake: ${model.runtimeType}'),
  };

  ModelSpec? active(ModelFileManager manager) => switch (this) {
    _Role.embedder => manager.activeEmbeddingModel,
    _Role.stt => manager.activeSttModel,
    _Role.tts => manager.activeTtsModel,
  };
}

/// A model of each role installed under one slot from [base] (another base
/// is another source of the same slot); `/broken/` fails its download.
enum _Replaced {
  inference,
  embedder,
  stt,
  tts;

  void register() => switch (this) {
    _Replaced.inference =>
      EngineRegistry.instance
        ..reset()
        ..registerAll([_FakeEngine()]),
    _Replaced.embedder => EmbeddingRegistry.instance.registerAll([
      _FakeEmbeddingBackend(),
    ]),
    _Replaced.stt => SttRegistry.instance.registerAll([_FakeSttBackend()]),
    _Replaced.tts => TtsRegistry.instance.registerAll([_FakeTtsBackend()]),
  };

  Future<void> install(String base) => switch (this) {
    _Replaced.inference => FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('$base/llm.task').install(),
    _Replaced.embedder =>
      FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('$base/embedder.tflite')
          .tokenizerFromNetwork('$base/tokenizer.json')
          .install(),
    _Replaced.stt =>
      FlutterEdgeAi.installStt()
          .modelFromNetwork('$base/stt.tflite')
          .tokenizerFromNetwork('$base/stt_tokenizer.json')
          .ofType(SttModelType.moonshine)
          .install(),
    _Replaced.tts =>
      FlutterEdgeAi.installTts()
          .fromNetwork('$base/matcha/')
          .ofType(TtsModelType.matcha)
          .install(),
  };

  /// The spec [install] installs from [base], as an app would hand it to
  /// the manager's `ensureModelReadyFromSpec`.
  ModelSpec spec(String base) => switch (this) {
    _Replaced.inference => InferenceModelSpec(
      name: 'llm',
      modelSource: ModelSource.network('$base/llm.task'),
      modelType: ModelType.gemmaIt,
    ),
    _Replaced.embedder => EmbeddingModelSpec(
      name: 'embedder',
      modelSource: ModelSource.network('$base/embedder.tflite'),
      tokenizerSource: ModelSource.network('$base/tokenizer.json'),
    ),
    _Replaced.stt => SttModelSpec(
      name: 'stt',
      modelSource: ModelSource.network('$base/stt.tflite'),
      tokenizerSource: ModelSource.network('$base/stt_tokenizer.json'),
      sttModelType: SttModelType.moonshine,
    ),
    _Replaced.tts => TtsModelSpec(
      name: 'matcha',
      sources: [
        for (final fn in TtsModelType.matcha.manifest)
          ModelSource.network('$base/matcha/$fn'),
      ],
      ttsModelType: TtsModelType.matcha,
    ),
  };

  Future<Object> getActive() async => switch (this) {
    _Replaced.inference => await FlutterEdgeAi.getActiveModel(maxTokens: 1024),
    _Replaced.embedder => await FlutterEdgeAi.getActiveEmbedder(),
    _Replaced.stt => await FlutterEdgeAi.getActiveStt(),
    _Replaced.tts => await FlutterEdgeAi.getActiveTts(),
  };

  bool isClosed(Object model) => switch (model) {
    InferenceModel() => model.isClosed,
    EmbeddingModel() => model.isClosed,
    _FakeSpeechRecognizer() => model.closeCalls > 0,
    _FakeSpeechSynthesizer() => model.closeCalls > 0,
    _ => throw StateError('not a fake: ${model.runtimeType}'),
  };

  ModelSpec? active(ModelFileManager manager) => switch (this) {
    _Replaced.inference => manager.activeInferenceModel,
    _Replaced.embedder => manager.activeEmbeddingModel,
    _Replaced.stt => manager.activeSttModel,
    _Replaced.tts => manager.activeTtsModel,
  };

  /// The desktop shell keeps its manager and cached models between tests.
  Future<void> clear() => switch (this) {
    _Replaced.inference =>
      FlutterEdgeAiPlugin.instance.modelManager.clearActiveInferenceIdentity(),
    _Replaced.embedder => FlutterEdgeAi.clearActiveEmbeddingIdentity(),
    _Replaced.stt => FlutterEdgeAi.clearActiveSttIdentity(),
    _Replaced.tts => FlutterEdgeAi.clearActiveTtsIdentity(),
  };

  Future<void> uninstall() async => switch (this) {
    _Replaced.inference => await FlutterEdgeAi.uninstallModel('llm.task'),
    _Replaced.embedder => await FlutterEdgeAi.uninstallEmbedder(),
    _Replaced.stt => await FlutterEdgeAi.uninstallStt(),
    _Replaced.tts => await FlutterEdgeAi.uninstallTts(),
  };
}

final class _FakeEngine implements InferenceEngineProvider {
  @override
  String get name => 'Fake';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async => _FakeInferenceModel();
}

/// An engine of the catalog [catalog]: what S1 selects a pinned
/// installation's engine by.
final class _CatalogEngine
    implements InferenceEngineProvider, ModelCatalogSource {
  _CatalogEngine(this.catalog);

  final String catalog;
  final built = <_FakeInferenceModel>[];

  @override
  ModelCatalog get modelCatalog => fixtures.TestCatalog(catalog, const []);

  @override
  String get name => 'Engine of $catalog';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    final model = _FakeInferenceModel();
    built.add(model);
    return model;
  }
}

final class _FakeInferenceModel extends InferenceModel {
  bool _closed = false;

  @override
  Future<void> closeModel() async {
    if (_closed) return;
    _closed = true;
  }

  // The shell only closes and listens to the model it caches.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

enum _Shell {
  mobile,
  desktop;

  void install() => switch (this) {
    _Shell.mobile => FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile(),
    _Shell.desktop => FlutterEdgeAiDesktop.registerWith(),
  };
}

void _resetRegistries() {
  ServiceRegistry.reset();
  EmbeddingRegistry.instance.reset();
  SttRegistry.instance.reset();
  TtsRegistry.instance.reset();
  DecisionModelRegistry.instance.reset();
  ImageGeneratorRegistry.instance.reset();
}

Future<void> _installEmbedder() => FlutterEdgeAi.installEmbedder()
    .modelFromNetwork('https://example.com/b89/embedder.tflite')
    .tokenizerFromNetwork('https://example.com/b89/tokenizer.json')
    .install();

Future<void> _installStt() => FlutterEdgeAi.installStt()
    .modelFromNetwork('https://example.com/b89/stt.tflite')
    .tokenizerFromNetwork('https://example.com/b89/stt_tokenizer.json')
    .ofType(SttModelType.moonshine)
    .install();

Future<void> _installTts() => FlutterEdgeAi.installTts()
    .fromNetwork('https://example.com/b89/matcha/')
    .ofType(TtsModelType.matcha)
    .install();

/// Claims every spec and describes a 3-dimensional fake pass.
final class _FakeEmbeddingBackend extends EmbeddingBackendProvider {
  int describeCalls = 0;

  @override
  String get name => 'FakeEmbedding';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async {
    describeCalls++;
    return const EmbeddingPassDescriptor<String>(
      engineTag: 'Fake',
      factory: _buildFakePass,
      config: 'fake',
      activeBackend: PreferredBackend.cpu,
    );
  }
}

EmbeddingPass _buildFakePass(String _) => _FakePass();

final class _FakePass extends EmbeddingPass {
  @override
  // Images too, so a request for them rebuilds on the same files.
  Future<EmbeddingPassInfo> load() async => EmbeddingPassInfo(
    dimension: 3,
    modalities: {EmbeddingModality.text, EmbeddingModality.image},
    imageFormats: {EncodedMediaFormat.jpeg},
  );

  /// a… → x, b… → y, anything else → z: enough for a decider to tell two
  /// options apart.
  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) async =>
      switch (input.text?[0]) {
        'a' => const [1.0, 0.0, 0.0],
        'b' => const [0.0, 1.0, 0.0],
        _ => const [0.0, 0.0, 1.0],
      };

  @override
  Future<void> close() async {}
}

class _FakeSttBackend implements SttBackendProvider {
  final built = <_FakeSpeechRecognizer>[];

  @override
  String get name => 'FakeSTT';

  @override
  int get priority => 0;

  @override
  bool canHandle(SttModelSpec spec) => true;

  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async {
    final recognizer = _FakeSpeechRecognizer(config.language);
    built.add(recognizer);
    return recognizer;
  }
}

final class _FakeSpeechRecognizer extends SpeechRecognizer {
  _FakeSpeechRecognizer(this.language);

  int closeCalls = 0;

  /// Awaited by [close] before it ends, when set.
  Future<void> Function()? onClose;

  @override
  String? language;

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async =>
      'ok';

  @override
  Future<void> closeModel() async {
    closeCalls++;
    await onClose?.call();
  }
}

/// [_FakeSttBackend] of the catalog [catalog].
class _CatalogSttBackend extends _FakeSttBackend implements ModelCatalogSource {
  _CatalogSttBackend(this.catalog);

  final String catalog;

  @override
  String get name => 'STT of $catalog';

  @override
  ModelCatalog get modelCatalog => fixtures.TestCatalog(catalog, const []);
}

/// [_FakeEmbeddingBackend] of the catalog [catalog].
final class _CatalogEmbeddingBackend extends _FakeEmbeddingBackend
    implements ModelCatalogSource {
  _CatalogEmbeddingBackend(this.catalog);

  final String catalog;

  @override
  String get name => 'Embedding of $catalog';

  @override
  ModelCatalog get modelCatalog => fixtures.TestCatalog(catalog, const []);
}

/// Another catalog's embedding backend, last in the probe chain.
final class _LateCatalogEmbeddingBackend extends _FakeEmbeddingBackend
    implements ModelCatalogSource {
  @override
  int get priority => -1;

  @override
  ModelCatalog get modelCatalog =>
      fixtures.TestCatalog('other_catalog', const []);
}

/// Another catalog's TTS provider, last in the probe chain.
class _LateCatalogTtsBackend extends _OtherTtsBackend {
  @override
  int get priority => -1;
}

/// Another catalog's TTS provider, first in the probe chain.
class _OtherTtsBackend extends _FakeTtsBackend {
  @override
  String get name => 'OtherTTS';

  @override
  int get priority => 10;

  @override
  ModelCatalog get modelCatalog =>
      fixtures.TestCatalog('other_catalog', const []);
}

/// The provider of the fixtures' `test_catalog`: a catalog voice is pinned
/// to it (core 2.9.0, design 13).
class _FakeTtsBackend implements TtsBackendProvider, ModelCatalogSource {
  final built = <_FakeSpeechSynthesizer>[];

  @override
  ModelCatalog get modelCatalog =>
      fixtures.TestCatalog(fixtures.catalogName, const []);

  @override
  String get name => 'FakeTTS';

  @override
  int get priority => 0;

  @override
  bool canHandle(TtsModelSpec spec) => true;

  @override
  Future<SpeechSynthesizer> createModel(
    TtsModelSpec spec,
    RuntimeConfig config,
  ) async {
    final synthesizer = _FakeSpeechSynthesizer();
    built.add(synthesizer);
    return synthesizer;
  }
}

final class _FakeSpeechSynthesizer extends SpeechSynthesizer {
  int closeCalls = 0;

  @override
  int get sampleRate => 22050;

  @override
  Future<Uint8List> synthesize(String text) async => Uint8List(4);

  @override
  Future<void> closeModel() async {
    closeCalls++;
  }
}

class _FixedPathProviderPlatform extends PathProviderPlatform {
  _FixedPathProviderPlatform({
    required this.documentsPath,
    required this.appSupportPath,
  });

  final String documentsPath;
  final String appSupportPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;

  @override
  Future<String?> getApplicationSupportPath() async => appSupportPath;

  @override
  Future<String?> getTemporaryPath() async => Directory.systemTemp.path;
}

/// Writes the fixture wherever a download would land, instead of fetching.
class _FixtureDownloadService implements DownloadService {
  _FixtureDownloadService(this.bytes);

  final Uint8List bytes;

  /// Every URL downloaded with progress, in this process.
  static final downloaded = <String>[];

  /// Runs once, during the next download with progress.
  static Future<void> Function()? duringNext;

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    if (url.contains('/broken/')) throw Exception('download failed: $url');
    await File(targetPath).writeAsBytes(bytes);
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
    if (url.contains('/broken/')) throw Exception('download failed: $url');
    downloaded.add(url);
    final during = duringNext;
    duringNext = null;
    await during?.call();
    await File(targetPath).writeAsBytes(bytes);
    yield 100;
  }
}

/// What a later release leaves after a downgrade: the record of [id] names
/// a model type this release does not know.
Future<void> _recordAsLaterRelease(String id) async {
  final prefs = await SharedPreferences.getInstance();
  final record = jsonDecode(prefs.getString('model_$id')!) as Map;
  await prefs.setString(
    'model_$id',
    jsonEncode({...record, 'type': 'ModelType.hologram'}),
  );
}

/// Replaces the record [swap] names, once, with one of another source when
/// it is loaded: a reinstall that lands between two reads of an uninstall.
class _SwappingRepository extends SharedPreferencesModelRepository {
  String? swap;
  var _listed = false;

  /// The lookup of an id reads the records through here: the swap waits
  /// for it.
  @override
  Future<List<repo.ModelInfo>> listInstalled() async {
    final records = await super.listInstalled();
    _listed = swap != null;
    return records;
  }

  @override
  Future<repo.ModelInfo?> loadModel(String id) async {
    if (_listed && id == swap) {
      swap = null;
      _listed = false;
      final record = (await super.loadModel(id))!;
      await saveModel(
        repo.ModelInfo(
          id: record.id,
          source: ModelSource.network(
            'https://example.com/other/tokenizer.json',
          ),
          installedAt: record.installedAt,
          sizeBytes: record.sizeBytes,
          type: record.type,
          hasLoraWeights: record.hasLoraWeights,
        ),
      );
    }
    return super.loadModel(id);
  }
}

/// [_FakeImageGeneratorProvider] that ships the fixtures' catalog.
final class _CatalogImageGeneratorProvider extends _FakeImageGeneratorProvider
    implements ModelCatalogSource {
  _CatalogImageGeneratorProvider(this.variants, {super.claims});

  final List<CatalogVariant> variants;

  @override
  String get name => 'CatalogImageGenerator';

  @override
  ModelCatalog get modelCatalog => fixtures.TestCatalog(fixtures.catalogName, [
    fixtures.TestModel('tiny-image', variants),
  ]);
}

/// A provider of every image generation model, recording what it built.
final class _FakeImageGeneratorProvider extends ImageGeneratorProvider {
  _FakeImageGeneratorProvider({this.claims = true, this.priority = 0});

  @override
  final int priority;

  final bool claims;
  final built = <_FakeImageGenerator>[];

  /// For each build, how many generators built before it were still open.
  final openAtBuild = <int>[];

  /// What each generator's closeModel waits for, when set.
  Future<void>? closeGate;

  @override
  String get name => 'FakeImageGenerator';

  @override
  bool canHandle(ImageGenModelSpec spec) => claims;

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) async {
    final generator = _FakeImageGenerator(spec, files, config)
      ..closeGate = closeGate;
    openAtBuild.add(built.where((g) => !g.isClosed).length);
    built.add(generator);
    return generator;
  }
}

final class _FakeImageGenerator extends ImageGenerator {
  _FakeImageGenerator(this.spec, this.files, this.config);

  @override
  final ImageGenModelSpec spec;
  final InstallationFiles files;
  final RuntimeConfig config;

  var closeModelCalls = 0;
  Future<void>? closeGate;

  @override
  PreferredBackend get activeBackend =>
      config.preferredBackend ?? PreferredBackend.cpu;

  @override
  Future<void> closeModel() async {
    await closeGate;
    closeModelCalls++;
  }

  @override
  ImageGenerationTask runGeneration(ImageRequest request) =>
      throw UnimplementedError();
}

/// [_FakeDecisionProvider] that ships the fixtures' catalog.
final class _CatalogDecisionProvider extends _FakeDecisionProvider
    implements ModelCatalogSource {
  _CatalogDecisionProvider(this.variants, {super.refusal, super.claims});

  final List<CatalogVariant> variants;

  @override
  String get name => 'CatalogDecision';

  @override
  ModelCatalog get modelCatalog => fixtures.TestCatalog(fixtures.catalogName, [
    fixtures.TestModel('tiny-decision', variants),
  ]);
}

/// A provider of every decision model, recording what it built.
final class _FakeDecisionProvider extends DecisionModelProvider
    implements MultiModelEngine {
  _FakeDecisionProvider({
    this.refusal,
    this.priority = 0,
    this.failBuild = false,
    this.claims = true,
  });

  /// Whether it claims a model (canHandle).
  final bool claims;

  @override
  final int priority;

  /// createModel throws.
  final bool failBuild;

  /// What describe refuses with, when set.
  final String? refusal;
  final built = <_FakeDecisionModel>[];

  /// For each build, how many models built before it were still open.
  final openAtBuild = <int>[];

  /// What each build was given.
  final configs = <RuntimeConfig>[];

  @override
  String get name => 'FakeDecision';

  @override
  bool canHandle(DecisionModelSpec spec) => claims;

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) {
    if (refusal case final why?) throw DeciderUnsupportedException(why);
    return DecisionModelDescription(
      questionTypes: {DeciderQuestionType.choice},
      maxInputTokens: 256,
      backends: {PreferredBackend.cpu},
    );
  }

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) async {
    if (failBuild) throw StateError('the engine did not load');
    configs.add(config);
    final model = _FakeDecisionModel(spec, files, describe(spec));
    openAtBuild.add(built.where((m) => !m.isClosed).length);
    built.add(model);
    return model;
  }
}

/// A provider whose models cannot be open side by side.
final class _SingleModelDecisionProvider extends DecisionModelProvider {
  final _inner = _FakeDecisionProvider();

  List<_FakeDecisionModel> get built => _inner.built;

  @override
  String get name => 'SingleDecision';

  @override
  bool canHandle(DecisionModelSpec spec) => true;

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) =>
      _inner.describe(spec);

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => _inner.createModel(spec, files, config);
}

final class _FakeDecisionModel extends DecisionModel {
  _FakeDecisionModel(this.spec, this.files, this.description);

  @override
  final DecisionModelSpec spec;
  final InstallationFiles files;

  @override
  final DecisionModelDescription description;

  var closeModelCalls = 0;

  /// Thrown by [closeModel], when set.
  Object? closeError;

  @override
  PreferredBackend get activeBackend => PreferredBackend.cpu;

  @override
  Future<void> closeModel() async {
    closeModelCalls++;
    if (closeError case final e?) throw e;
  }

  final sessions = <_SlowSession>[];

  @override
  Future<DecisionSession> openSession(DecisionSessionRequest request) async {
    final session = _SlowSession();
    sessions.add(session);
    return session;
  }
}

/// A session whose close ends a moment later.
final class _SlowSession implements DecisionSession {
  var closed = false;

  @override
  Future<DeciderAnswer> answer(
    DeciderRequest request, {
    CancelToken? cancelToken,
  }) async => throw StateError('the engine stopped');

  @override
  Future<void> close() async {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    closed = true;
  }
}
