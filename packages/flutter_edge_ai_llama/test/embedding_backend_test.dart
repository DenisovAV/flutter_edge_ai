import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/engine.dart';
// ignore: implementation_imports — verifies actual embedding registry selection without changing the public SPI.
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';
import 'package:flutter_edge_ai_llama/src/embedding_platform.dart';
import 'package:flutter_edge_ai_llama/src/llama_embedding_backend.dart'
    show createLlamaEmbeddingBackendForTest, llamaEmbeddingWebForTest;
// ignore: implementation_imports — builds the tokenizer-less spec only core builds
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show embeddingSpecWithoutTokenizerFile;
import 'package:flutter_test/flutter_test.dart';
import 'package:llamadart/llamadart.dart' as llama;

EmbeddingModelSpec _spec(String filename) => EmbeddingModelSpec(
  name: 'embedding',
  modelSource: ModelSource.network('https://models.test/$filename'),
);
RuntimeConfig _config({
  PreferredBackend? backend,
  bool image = false,
  bool audio = false,
  String modelPath = '/models/eg2.gguf',
  String? tokenizerPath,
}) => RuntimeConfig(
  maxTokens: 0,
  modelPath: modelPath,
  tokenizerPath: tokenizerPath,
  preferredBackend: backend,
  supportImage: image,
  supportAudio: audio,
);

void main() {
  test(
    'claims self-contained GGUF and declares native CPU/GPU capabilities',
    () {
      const backend = LlamaEmbeddingBackend();
      expect(backend.canHandle(_spec('eg2.GGUF')), isTrue);
      expect(backend.canHandle(_spec('eg2.litertlm')), isFalse);
      expect(
        backend.canHandle(
          embeddingSpecWithoutTokenizerFile(
            name: 'mobilenet',
            modelSource: ModelSource.network('https://h/mobilenet.tflite'),
          ),
        ),
        isFalse,
      );
      expect(
        backend.canHandle(
          EmbeddingModelSpec(
            name: 'opaque download',
            modelSource: ModelSource.network(
              'https://models.test/download?id=123',
            ),
            modelFilename: 'eg2.GGUF',
          ),
        ),
        isTrue,
      );
      expect(
        backend.canHandle(
          EmbeddingModelSpec(
            name: 'separate tokenizer',
            modelSource: ModelSource.network('https://models.test/model.onnx'),
            tokenizerSource: ModelSource.network(
              'https://models.test/tokenizer.json',
            ),
          ),
        ),
        isFalse,
      );
      expect(backend.honouredBackends(_spec('eg2.gguf')), {
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      });
      expect(backend.backendFallback, isTrue);
    },
  );

  test('registry selects GGUF over a generic fallback in either order', () {
    final registry = EmbeddingRegistry.instance;
    registry.reset();
    addTearDown(registry.reset);
    const llamaBackend = LlamaEmbeddingBackend();
    const fallback = _GenericFallbackBackend();
    for (final providers in [
      [fallback, llamaBackend],
      [llamaBackend, fallback],
    ]) {
      registry.reset();
      registry.registerAll(providers);
      expect(registry.findFor(_spec('eg2.GGUF')), same(llamaBackend));
      expect(registry.findFor(_spec('eg2.litertlm')), same(fallback));
    }
  });

  test('refuses unsupported configuration without loading a runtime', () async {
    final backend = createLlamaEmbeddingBackendForTest(
      gpuRefusal: () => null,
      autoUsesCpu: () => false,
      loader: (_, _) async => fail('must not load'),
    );
    for (final config in [
      _config(image: true),
      _config(audio: true),
      _config(backend: PreferredBackend.npu),
      _config(tokenizerPath: '/models/tokenizer.json'),
      _config(modelPath: ''),
      _config(modelPath: 'opfs://eg2.gguf'),
    ]) {
      await expectLater(
        backend.describe(_spec('eg2.gguf'), config),
        throwsA(isA<EmbeddingLoadException>()),
      );
    }
  });

  test('an OPFS stream is refused by name on the web', () async {
    await expectLater(
      const LlamaEmbeddingBackend().describe(
        _spec('eg2.gguf'),
        _config(modelPath: 'opfs://eg2.gguf'),
      ),
      throwsA(
        isA<EmbeddingLoadException>().having(
          (e) => e.message,
          'reason',
          contains(kIsWeb ? 'cacheApi' : 'local GGUF model path'),
        ),
      ),
    );
  });

  group('native embedding pass', () {
    late _Engine engine;
    late LlamaEmbeddingBackend backend;
    late int loadAttempts;
    setUp(() {
      engine = _Engine();
      loadAttempts = 0;
      backend = createLlamaEmbeddingBackendForTest(
        gpuRefusal: () => null,
        autoUsesCpu: () => false,
        loader: (path, params) async {
          loadAttempts++;
          expect(path, '/models/eg2.gguf');
          expect(params.contextSize, 1024);
          expect(params.batchSize, 1024);
          expect(params.microBatchSize, 1024);
          expect(params.maxParallelSequences, 1);
          return engine;
        },
      );
    });

    Future<EmbeddingPass> pass({PreferredBackend? request}) async {
      final descriptor = await backend.describe(
        _spec('eg2.gguf'),
        _config(backend: request),
      );
      expect(descriptor.activeBackend, isNull);
      final pass = descriptor.build();
      addTearDown(pass.close);
      return pass;
    }

    test('reports output projection dimension and loaded backend', () async {
      engine.backendName = 'Metal';
      final p = await pass(request: PreferredBackend.gpu);
      final info = await p.load();
      expect(info.dimension, 2);
      expect(info.maxInputTokens, 1024);
      expect(info.modalities, {EmbeddingModality.text});
      expect(info.activeBackend, PreferredBackend.gpu);
      for (final task in TaskType.values) {
        expect(await p.embed(EmbeddingInput.text('text'), task), [1.0, 0.0]);
        expect(engine.inputs.last, '${task.prefix}text');
      }
      await p.close();
      await p.close();
      expect(engine.disposals, 1);
    });

    test(
      'unknown runtime accelerator fails instead of guessing placement',
      () async {
        engine.backendName = 'unreported';
        await expectLater(
          (await pass()).load(),
          throwsA(isA<EmbeddingLoadException>()),
        );
      },
      // The web never reads the name; see 'web placement'.
      skip: kIsWeb,
    );

    // Web placement: the bridge's own n_gpu_layers decides, never the device
    // name; an unreported probe is unknown, never cpu.
    group('web placement', () {
      setUp(() => llamaEmbeddingWebForTest = true);
      tearDown(() => llamaEmbeddingWebForTest = null);

      Future<PreferredBackend?> place({
        String name = 'WebGPU, CPU',
        String? layers,
        bool probe = false,
        PreferredBackend? request,
      }) async {
        engine
          ..backendName = name
          ..gpuActive = probe
          ..deriveLayers = false;
        if (layers == null) {
          engine.metadata.remove('llamadart.webgpu.n_gpu_layers');
        } else {
          engine.metadata['llamadart.webgpu.n_gpu_layers'] = layers;
        }
        return (await (await pass(request: request)).load()).activeBackend;
      }

      for (final name in ['WebGPU, CPU', 'WebGPU (Web)', 'CPU', 'wasm']) {
        test('"$name" with 0 GPU layers is cpu, with 33 is gpu', () async {
          expect(
            await place(name: name, layers: '0', probe: true),
            PreferredBackend.cpu,
          );
          expect(
            await place(name: name, layers: '33', probe: false),
            PreferredBackend.gpu,
          );
        });
      }

      test('an auto load whose GPU attempt fell back to 0 layers is cpu and '
          'warns', () async {
        final messages = <String>[];
        await runZoned(
          () async => expect(
            await place(name: 'WebGPU (Web)', layers: '0', probe: true),
            PreferredBackend.cpu,
          ),
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, m) => messages.add(m),
          ),
        );
        expect(
          messages.single,
          contains('requested GPU layers but selected CPU'),
        );
      });

      test('without the layer count the probe says gpu, never cpu', () async {
        expect(
          await place(name: 'WebGPU (Web)', probe: true),
          PreferredBackend.gpu,
        );
      });

      test('without the layer count and an unreported probe the load is '
          'refused, even for a bare name', () async {
        for (final name in ['WebGPU (Web)', 'WebGPU, CPU']) {
          await expectLater(
            place(name: name, probe: false),
            throwsA(
              isA<EmbeddingLoadException>().having(
                (e) => e.message,
                'unknown',
                contains('unknown'),
              ),
            ),
          );
        }
      });

      test('a cpu request that the bridge put on the GPU is refused', () async {
        await expectLater(
          place(layers: '33', request: PreferredBackend.cpu),
          throwsA(isA<EmbeddingLoadException>()),
        );
      });

      test('explicit gpu that llamadart refuses retries on cpu with a '
          'warning', () async {
        final attempts = <llama.ComputeDevice>[];
        final candidate = createLlamaEmbeddingBackendForTest(
          autoUsesCpu: () => false,
          loader: (path, params) async {
            attempts.add(params.device);
            if (params.device == llama.ComputeDevice.gpu) {
              throw llama.LlamaUnsupportedException('no WebGPU here');
            }
            engine.metadata['llamadart.webgpu.n_gpu_layers'] = '0';
            return engine;
          },
        );
        final p = (await candidate.describe(
          _spec('eg2.gguf'),
          _config(backend: PreferredBackend.gpu),
        )).build();
        addTearDown(p.close);
        final messages = <String>[];
        await runZoned(
          () async =>
              expect((await p.load()).activeBackend, PreferredBackend.cpu),
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, m) => messages.add(m),
          ),
        );
        expect(attempts, [llama.ComputeDevice.gpu, llama.ComputeDevice.cpu]);
        expect(messages.single, contains('GPU embedding load unavailable'));
        expect(messages.single, contains('retrying on CPU'));
      });
    });

    test('default GPU fallback reports the loaded CPU', () async {
      expect(
        (await (await pass(
          request: PreferredBackend.gpu,
        )).load()).activeBackend,
        PreferredBackend.cpu,
      );
    });

    test(
      'overflow maps exact fields; arbitrary errors stay engine failures',
      () async {
        final p = await pass();
        await p.load();
        engine.failure = llama.LlamaEmbeddingInputTooLongException(
          'overflow',
          maxInputTokens: 1024,
          actualTokens: 1027,
        );
        await expectLater(
          p.embed(EmbeddingInput.text('large'), TaskType.none),
          throwsA(
            isA<EmbeddingInputTooLongException>()
                .having((e) => e.maxInputTokens, 'limit', 1024)
                .having((e) => e.actualTokens, 'count', 1027),
          ),
        );
        engine.failure = llama.LlamaInferenceException(
          'input overflow words are not a contract',
        );
        await expectLater(
          p.embed(EmbeddingInput.text('text'), TaskType.none),
          throwsA(isA<EmbeddingEngineException>()),
        );
        engine.failure = null;
        expect(await p.embed(EmbeddingInput.text('short'), TaskType.none), [
          1,
          0,
        ]);
      },
    );

    test(
      'strict GPU mismatch fails as a load exception and closes once',
      () async {
        final strict = createLlamaEmbeddingBackendForTest(
          gpuRefusal: () => null,
          autoUsesCpu: () => false,
          loader: (_, _) async => engine,
          backendFallback: false,
        );
        final p = (await strict.describe(
          _spec('eg2.gguf'),
          _config(backend: PreferredBackend.gpu),
        )).build();
        await expectLater(p.load(), throwsA(isA<EmbeddingLoadException>()));
        await p.close();
        expect(engine.disposals, 1);
      },
    );

    for (final placement in [
      (
        request: PreferredBackend.cpu,
        loaded: 'CPU',
        active: PreferredBackend.cpu,
      ),
      (
        request: PreferredBackend.gpu,
        loaded: 'Metal',
        active: PreferredBackend.gpu,
      ),
      (request: null, loaded: 'CPU', active: PreferredBackend.cpu),
      (request: null, loaded: 'Metal', active: PreferredBackend.gpu),
    ]) {
      test(
        'strict ${placement.request?.name ?? "auto"} accepts ${placement.loaded}',
        () async {
          engine.backendName = placement.loaded;
          var attempts = 0;
          final strict = createLlamaEmbeddingBackendForTest(
            gpuRefusal: () => null,
            autoUsesCpu: () => false,
            backendFallback: false,
            loader: (path, _) async {
              expect(path, '/models/strict embedding.gguf');
              attempts++;
              return engine;
            },
          );
          final p = (await strict.describe(
            _spec('eg2.gguf'),
            _config(
              backend: placement.request,
              modelPath: '/models/strict embedding.gguf',
            ),
          )).build();
          addTearDown(p.close);
          expect((await p.load()).activeBackend, placement.active);
          expect(attempts, 1);
          expect(await p.embed(EmbeddingInput.text('valid'), TaskType.none), [
            1,
            0,
          ]);
        },
      );
    }

    for (final request in [null, PreferredBackend.gpu, PreferredBackend.cpu]) {
      for (final fallback in [false, true]) {
        for (final cause in [
          llama.LlamaUnsupportedException('backend unavailable'),
          llama.LlamaBackendInitializationException('backend unavailable'),
          llama.LlamaContextException('context unavailable'),
          TimeoutException('worker initialization timed out'),
        ]) {
          test(
            '${request?.name ?? "auto"}, fallback=$fallback, '
            '${cause.runtimeType}: retry policy and warning ordering',
            () async {
              final events = <String>[];
              final paramsSeen = <llama.ModelParams>[];
              final messages = <String>[];
              final retries =
                  fallback &&
                  request == PreferredBackend.gpu &&
                  cause is llama.LlamaUnsupportedException;
              final candidate = createLlamaEmbeddingBackendForTest(
                gpuRefusal: () => null,
                autoUsesCpu: () => false,
                backendFallback: fallback,
                loader: (path, params) async {
                  expect(path, '/models/installed embedding.gguf');
                  expect(params.contextSize, 1024);
                  expect(params.batchSize, 1024);
                  expect(params.microBatchSize, 1024);
                  expect(params.maxParallelSequences, 1);
                  paramsSeen.add(params);
                  if (paramsSeen.length == 1) {
                    events.add('load');
                    await Future<void>.delayed(Duration.zero);
                    events.add('cleanup'); // atomic SDK loader contract
                    throw cause;
                  }
                  events.add('retry');
                  expect(events, ['load', 'cleanup', 'warning', 'retry']);
                  expect(params.device, llama.ComputeDevice.cpu);
                  expect(params.gpuLayers, 0);
                  return engine;
                },
              );
              final p = (await candidate.describe(
                _spec('eg2.gguf'),
                _config(
                  backend: request,
                  modelPath: '/models/installed embedding.gguf',
                ),
              )).build();
              await runZoned(
                () async {
                  if (retries) {
                    expect(
                      (await p.load()).activeBackend,
                      PreferredBackend.cpu,
                    );
                  } else {
                    await expectLater(
                      p.load(),
                      throwsA(
                        isA<EmbeddingLoadException>().having(
                          (e) => e.cause,
                          'cause',
                          same(cause),
                        ),
                      ),
                    );
                  }
                },
                zoneSpecification: ZoneSpecification(
                  print: (_, _, _, message) {
                    messages.add(message);
                    events.add('warning');
                  },
                ),
              );
              expect(paramsSeen.length, retries ? 2 : 1);
              expect(paramsSeen.first.device, switch (request) {
                PreferredBackend.cpu => llama.ComputeDevice.cpu,
                PreferredBackend.gpu => llama.ComputeDevice.gpu,
                _ => llama.ComputeDevice.auto,
              });
              expect(
                paramsSeen.first.gpuLayers,
                request == PreferredBackend.cpu
                    ? 0
                    : llama.ModelParams.maxGpuLayers,
              );
              if (retries) {
                expect(messages, hasLength(1));
                expect(messages.single, contains('WARNING: GPU'));
                expect(
                  messages.single,
                  allOf(
                    contains(cause.toString()),
                    contains('retrying on CPU'),
                  ),
                );
              } else {
                expect(messages, isEmpty);
              }
              await p.close();
            },
          );
        }
      }
    }

    for (final fallback in [false, true]) {
      test(
        'macOS x64 guard refuses GPU before loader; fallback=$fallback',
        () async {
          final paramsSeen = <llama.ModelParams>[];
          var guards = 0;
          final candidate = createLlamaEmbeddingBackendForTest(
            autoUsesCpu: () => false,
            backendFallback: fallback,
            gpuRefusal: () {
              guards++;
              return nativeEmbeddingGpuRefusal(
                isAndroid: false,
                isIOS: false,
                isMacosX64: true,
                readVariable: (_) => fail('macOS must not query simulator'),
              );
            },
            loader: (path, params) async {
              expect(path, '/models/eg2.gguf');
              paramsSeen.add(params);
              expect(params.device, llama.ComputeDevice.cpu);
              expect(params.gpuLayers, 0);
              expect(params.contextSize, 1024);
              expect(params.batchSize, 1024);
              expect(params.microBatchSize, 1024);
              expect(params.maxParallelSequences, 1);
              return engine;
            },
          );
          final p = (await candidate.describe(
            _spec('eg2.gguf'),
            _config(backend: PreferredBackend.gpu),
          )).build();
          addTearDown(p.close);
          if (fallback) {
            expect((await p.load()).activeBackend, PreferredBackend.cpu);
          } else {
            await expectLater(
              p.load(),
              throwsA(
                isA<EmbeddingLoadException>().having(
                  (e) => e.cause,
                  'guard error',
                  isA<llama.LlamaUnsupportedException>().having(
                    (e) => e.message,
                    'reason',
                    contains('macOS x64/Rosetta'),
                  ),
                ),
              ),
            );
          }
          expect(guards, 1);
          expect(paramsSeen, hasLength(fallback ? 1 : 0));
        },
        // The web stub of the platform seam has no host guard to exercise.
        skip: kIsWeb,
      );
    }

    Future<List<String>> autoLoadMessages(
      String? refusal, {
      required bool autoUsesCpu,
      String backendName = 'CPU',
      PreferredBackend expected = PreferredBackend.cpu,
    }) async {
      engine.backendName = backendName;
      final messages = <String>[];
      final candidate = createLlamaEmbeddingBackendForTest(
        gpuRefusal: () => refusal,
        autoUsesCpu: () => autoUsesCpu,
        loader: (path, params) async {
          expect(params.device, llama.ComputeDevice.auto);
          expect(params.gpuLayers, greaterThan(0));
          return engine;
        },
      );
      final p = (await candidate.describe(
        _spec('eg2.gguf'),
        _config(),
      )).build();
      addTearDown(p.close);
      await runZoned(
        () async => expect((await p.load()).activeBackend, expected),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, message) => messages.add(message),
        ),
      );
      return messages;
    }

    test('successful automatic CPU selection warns once', () async {
      final messages = await autoLoadMessages(null, autoUsesCpu: false);
      expect(messages, hasLength(1));
      expect(
        messages.single,
        contains('requested GPU layers but selected CPU'),
      );
    });

    test(
      'automatic CPU selection is silent where llamadart picks CPU',
      () async {
        expect(await autoLoadMessages(null, autoUsesCpu: true), isEmpty);
      },
    );

    test('automatic CPU warning ignores explicit GPU refusal', () async {
      expect(
        await autoLoadMessages('guarded platform', autoUsesCpu: false),
        hasLength(1),
      );
    });

    test('automatic GPU selection does not warn', () async {
      expect(
        await autoLoadMessages(
          null,
          autoUsesCpu: false,
          backendName: 'Metal',
          expected: PreferredBackend.gpu,
        ),
        isEmpty,
      );
    });

    test(
      'CPU request refuses GPU placement and disposes exactly once',
      () async {
        engine.backendName = 'Metal';
        final p = await pass(request: PreferredBackend.cpu);
        await expectLater(p.load(), throwsA(isA<EmbeddingLoadException>()));
        await p.close();
        await p.close();
        expect(engine.disposals, 1);
      },
    );

    test('a non-llama.cpp runtime is refused and disposed once', () async {
      engine.loadedRuntime = llama.LlamaRuntime.liteRtLm;
      final p = await pass();
      await expectLater(p.load(), throwsA(isA<EmbeddingLoadException>()));
      await p.close();
      await p.close();
      expect(engine.disposals, 1);
    });

    for (final invalid in <String, List<double>>{
      'zero': [0, 0],
      'nan': [double.nan, 0],
      'infinity': [double.infinity, 0],
      'non-unit': [0.5, 0],
      'near-unit outside tolerance': [1.01, 0],
      'wrong dimension': [1, 0, 0],
    }.entries) {
      test(
        'runtime ${invalid.key} vector fails once and permits recovery',
        () async {
          final p = await pass();
          await p.load();
          engine.vector = invalid.value;
          await expectLater(
            p.embed(EmbeddingInput.text('bad'), TaskType.none),
            throwsA(
              isA<EmbeddingEngineException>().having(
                (e) => e.cause,
                'no double wrapping',
                isNull,
              ),
            ),
          );
          engine.vector = [1, 0];
          expect(await p.embed(EmbeddingInput.text('good'), TaskType.none), [
            1,
            0,
          ]);
        },
      );
    }

    for (final overflow in [false, true]) {
      test(
        'preserves the SDK ${overflow ? "overflow" : "failure"} stack',
        () async {
          final p = await pass();
          await p.load();
          final originalStack = StackTrace.fromString(
            'embedding-sdk-original-stack',
          );
          final original = overflow
              ? llama.LlamaEmbeddingInputTooLongException(
                  'overflow',
                  maxInputTokens: 1024,
                  actualTokens: 1027,
                )
              : llama.LlamaInferenceException('SDK failure');
          engine.failure = original;
          engine.failureStack = originalStack;
          try {
            await p.embed(EmbeddingInput.text('text'), TaskType.none);
            fail('The SDK failure must be reported');
          } catch (error, stack) {
            if (overflow) {
              expect(error, isA<EmbeddingInputTooLongException>());
            } else {
              expect(
                error,
                isA<EmbeddingEngineException>().having(
                  (e) => e.cause,
                  'original SDK cause',
                  same(original),
                ),
              );
            }
            expect(stack.toString(), originalStack.toString());
          }
        },
      );
    }

    test(
      'invalid runtime vector reports dimension, finiteness and norm',
      () async {
        final p = await pass();
        await p.load();
        engine.vector = [1.01, 0];
        await expectLater(
          p.embed(EmbeddingInput.text('bad'), TaskType.none),
          throwsA(
            isA<EmbeddingEngineException>().having(
              (e) => e.message,
              'vector diagnostics',
              allOf(
                contains('expected dimension: 2'),
                contains('actual dimension: 2'),
                contains('finite: true'),
                contains('squared norm: 1.0201'),
              ),
            ),
          ),
        );
      },
    );

    test('accepts vectors within the tight unit-norm tolerance', () async {
      engine.vector = [1.0004, 0];
      final p = await pass();
      expect((await p.load()).dimension, 2);
      expect(await p.embed(EmbeddingInput.text('valid'), TaskType.none), [
        1.0004,
        0,
      ]);
    });

    test('corrupt model load is not retried as GPU availability', () async {
      var attempts = 0;
      final cause = llama.LlamaModelException('invalid GGUF');
      final candidate = createLlamaEmbeddingBackendForTest(
        gpuRefusal: () => null,
        autoUsesCpu: () => false,
        loader: (_, _) async {
          attempts++;
          throw cause;
        },
      );
      final p = (await candidate.describe(
        _spec('eg2.gguf'),
        _config(backend: PreferredBackend.gpu),
      )).build();
      await expectLater(
        p.load(),
        throwsA(
          isA<EmbeddingLoadException>().having(
            (e) => e.cause,
            'cause',
            same(cause),
          ),
        ),
      );
      expect(attempts, 1);
      await p.close();
    });

    test(
      'CPU retry failure preserves both errors, second cause and stack',
      () async {
        var attempts = 0;
        final cause = llama.LlamaBackendInitializationException(
          'CPU unavailable',
        );
        final secondStack = StackTrace.fromString('cpu-retry-original-stack');
        final candidate = createLlamaEmbeddingBackendForTest(
          gpuRefusal: () => null,
          autoUsesCpu: () => false,
          loader: (_, _) async {
            if (++attempts == 1) {
              throw llama.LlamaUnsupportedException('GPU unavailable');
            }
            Error.throwWithStackTrace(cause, secondStack);
          },
        );
        final p = (await candidate.describe(
          _spec('eg2.gguf'),
          _config(backend: PreferredBackend.gpu),
        )).build();
        await expectLater(
          p.load().catchError((Object error, StackTrace stack) {
            expect(stack.toString(), secondStack.toString());
            expect(
              (error as EmbeddingLoadException).message,
              allOf(contains('GPU unavailable'), contains('CPU unavailable')),
            );
            Error.throwWithStackTrace(error, stack);
          }),
          throwsA(
            isA<EmbeddingLoadException>().having(
              (e) => e.cause,
              'cause',
              same(cause),
            ),
          ),
        );
        expect(attempts, 2);
        await p.close();
      },
    );

    for (final metadata in [
      (
        key: 'general.architecture',
        value: 'bert',
        detail: 'architecture: bert',
      ),
      (
        key: 'gemma-embedding2.pooling_type',
        value: '3',
        detail: 'pooling type: 3',
      ),
      (
        key: 'gemma-embedding2.embedding_length_out',
        value: '512',
        detail: 'declared embedding_length_out: 512',
      ),
    ]) {
      test('load refusal reports ${metadata.key}', () async {
        engine.metadata[metadata.key] = metadata.value;
        final p = await pass();
        await expectLater(
          p.load(),
          throwsA(
            isA<EmbeddingLoadException>().having(
              (e) => e.message,
              'observed metadata',
              contains(metadata.detail),
            ),
          ),
        );
      });
    }

    for (final scenario in [
      'architecture',
      'pooling',
      'capability',
      'context',
      'dimension',
      'missing output dimension',
      'near-unit outside tolerance',
      'zero',
      'nan',
      'infinity',
      'non-unit',
    ]) {
      test('refuses unqualified $scenario and closes its runtime', () async {
        switch (scenario) {
          case 'architecture':
            engine.metadata['general.architecture'] = 'bert';
          case 'pooling':
            engine.metadata['gemma-embedding2.pooling_type'] = '3';
          case 'capability':
            engine.supported = false;
          case 'context':
            engine.context = 512;
          case 'dimension':
            engine.metadata['gemma-embedding2.embedding_length_out'] = '512';
          case 'missing output dimension':
            engine.metadata.remove('gemma-embedding2.embedding_length_out');
          case 'near-unit outside tolerance':
            engine.vector = [1.01, 0];
          case 'zero':
            engine.vector = [0, 0];
          case 'nan':
            engine.vector = [double.nan, 0];
          case 'infinity':
            engine.vector = [double.infinity, 0];
          case 'non-unit':
            engine.vector = [0.5, 0];
        }
        final p = await pass();
        await expectLater(p.load(), throwsA(isA<EmbeddingLoadException>()));
        await p.close();
        expect(engine.disposals, 1);
        expect(loadAttempts, 1);
      });
    }
  });
}

final class _Engine extends llama.LlamaEngine {
  _Engine() : super(llama.LlamaBackend());
  final metadata = <String, String>{
    'general.architecture': 'gemma-embedding2',
    'gemma-embedding2.pooling_type': '1',
    'gemma-embedding2.embedding_length': '512',
    'gemma-embedding2.embedding_length_out': '2',
  };
  String backendName = 'CPU';
  llama.LlamaRuntime? loadedRuntime = llama.LlamaRuntime.llamaCpp;
  bool supported = true;
  int context = 1024;
  int disposals = 0;
  Object? failure;
  StackTrace? failureStack;
  List<double> vector = [1, 0];
  final inputs = <String>[];
  @override
  llama.LlamaRuntime? get runtime => loadedRuntime;
  @override
  Future<Map<String, String>> getMetadata() async => deriveLayers
      ? {
          ...metadata,
          // What the web bridge reports; native ignores it.
          'llamadart.webgpu.n_gpu_layers': backendName == 'CPU' ? '0' : '33',
        }
      : metadata;
  bool deriveLayers = true;
  @override
  Future<llama.LlamaEmbeddingCapabilities> get embeddingCapabilities async =>
      llama.LlamaEmbeddingCapabilities(text: supported);
  @override
  Future<int> getContextSize() async => context;
  @override
  Future<String> getBackendName() async => backendName;
  bool gpuActive = false;
  @override
  Future<bool> isGpuSupported() async => gpuActive;
  @override
  Future<List<double>> embed(String text, {bool normalize = true}) async {
    expect(normalize, isTrue);
    inputs.add(text);
    if (failure case final error?) {
      Error.throwWithStackTrace(error, failureStack ?? StackTrace.current);
    }
    return vector;
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }
}

// This is an overlapping generic fallback, not a fake LiteRT implementation.
// Real LiteRT does not claim self-contained GGUF; this deliberately overlaps
// so the actual registry's priority ordering is exercised in both orders.
final class _GenericFallbackBackend extends EmbeddingBackendProvider {
  const _GenericFallbackBackend();

  @override
  String get name => 'generic test fallback';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async => throw UnsupportedError('routing-only test provider');
}
