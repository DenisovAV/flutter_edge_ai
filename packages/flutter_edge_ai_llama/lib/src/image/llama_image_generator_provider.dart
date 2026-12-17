// Core's image generation role is experimental and may change in a minor
// release; its use draws the experimental_member_use warning.
// ignore_for_file: experimental_member_use

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';
import 'package:llamadart/llamadart.dart' as llama;

import 'image_engine.dart';
import 'image_errors.dart';
import 'image_host.dart';
import 'image_platform.dart';

const _providerName = 'llamadart image generation';

/// Text-to-image through llamadart's experimental image runtime
/// (stable-diffusion.cpp), for core's image generation role. Experimental,
/// as the role is.
///
/// Register in `FlutterEdgeAi.initialize(imageGenerators: [...])` and install
/// the model's files with `FlutterEdgeAi.installImageGenerator()`. The first
/// file is the main model (a checkpoint or a diffusion model), the others its
/// components. Each file has its role (llamadart's `ImageModelRole` name, such
/// as `checkpoint` or `taesd`) or none, in which case llamadart reads it from
/// the file; a role llamadart does not know is refused at the load. It claims
/// a model whose files include a `.gguf` or `.safetensors` file, on native
/// platforms only: on the web no provider claims it, so core refuses the
/// install before any download.
///
/// The app bundles the runtime in its root `pubspec.yaml`, per platform:
///
/// ```yaml
/// hooks:
///   user_defines:
///     llamadart:
///       llamadart_native_runtimes:
///         default: [llama_cpp]
///         platforms:
///           android: [llama_cpp, stable_diffusion]
///           linux: [llama_cpp, stable_diffusion]
///           windows: [llama_cpp, stable_diffusion]
///       llamadart_stable_diffusion_backends:
///         platforms:
///           linux: [vulkan]
///           windows: [vulkan]
/// ```
///
/// A list replaces llamadart's default, so keep `llama_cpp` when the app also
/// runs `LlamaEngineProvider`. Without `llamadart_stable_diffusion_backends`
/// the image runtime follows `llamadart_native_backends`. Without the
/// runtime the load fails with [ImageGenUnsupportedException], whose message
/// names the key. It adds about 51 MB to an Android arm64 APK. Android x86_64
/// has no image runtime. Image generation has not run on iOS or macOS: they
/// need a companion package this provider does not set up, so do not name
/// `stable_diffusion` for them in the hook.
///
/// Backends:
/// - unset: what has run on the host: llamadart's choice on Linux x64 (Vulkan
///   when the app bundles it), the CPU elsewhere (on macOS too, where
///   llamadart's own choice would be Metal);
/// - [PreferredBackend.cpu]: everywhere the runtime loads;
/// - [PreferredBackend.gpu]: on Linux x64 only for now; refused by name before
///   the load elsewhere. A GPU request llamadart would run on the CPU is
///   refused, never run there;
/// - [PreferredBackend.npu]: refused.
///
/// The generator reports where it runs (`activeBackend`) and llamadart's
/// backend name (`activeDevice`: `CPU`, `Vulkan0`).
///
/// llamadart runs one generation or load at a time per isolate and does not
/// guard across isolates: do not run a second image generator in another
/// isolate. Its memory check stays on: on Android, Linux, iOS and macOS a
/// model that does not fit is refused with [ImageGenMemoryException]. On
/// Windows, on a GPU that does not report its memory, and with the
/// `SD_VK_DEVICE` environment variable set, llamadart never refuses a load.
/// No content filter runs on the prompt or the images.
///
/// On Linux and Windows a cancel takes effect when the current generation
/// (all `count` images) finishes: it is made, then discarded, and the task
/// ends with [ImageGenCancelledException]. Stopping llamadart's image runtime
/// throws a C++ exception, which aborted a Flutter 3.50 app on Linux
/// (flutter/flutter#196402: `libflutter_linux_gtk.so` exports its own
/// unwinder); a Flutter cancel has
/// not run on Windows. `close()` waits the same way, which can exceed core's
/// 60-second close warning. On Android a cancel or close stops the running
/// generation before it finishes, but not at once (Galaxy S24 CPU: `cancel()`
/// took 10.6 s during the sampling of a four-step image, where a whole
/// one-step image takes 13 s). See `doc/image_generation.md`.
///
/// A model's licence binds the app that ships it. SD-Turbo's, the Stability
/// AI Community License (https://stability.ai/community-license), is free
/// only to individuals and organisations under US$1M in annual revenue
/// (above that, an Enterprise licence), requires registering with Stability
/// AI for commercial use, and binds use to Stability AI's Acceptable Use
/// Policy. An app that distributes it gives users a copy of the licence,
/// keeps its attribution notice in a NOTICE file ("This Stability AI Model is
/// licensed under the Stability AI Community License, Copyright © Stability
/// AI Ltd. All Rights Reserved") and shows "Powered by Stability AI".
final class LlamaImageGeneratorProvider extends ImageGeneratorProvider {
  /// [threads] for the runtime's CPU work; 0 lets it choose.
  const LlamaImageGeneratorProvider({this.threads = 0})
    : assert(threads >= 0, 'threads is 0 (the runtime chooses) or more'),
      _loader = null,
      _host = null,
      _cancelRunsToEnd = null;

  const LlamaImageGeneratorProvider._(
    this._loader,
    this._host,
    this._cancelRunsToEnd, {
    this.threads = 0,
  });

  /// Threads for the runtime's CPU work; 0 lets it choose.
  final int threads;

  final ImageEngineLoader? _loader;
  final ImageGenHost Function()? _host;
  final bool Function()? _cancelRunsToEnd;

  ImageGenHost get _currentHost => (_host ?? currentImageGenHost)();

  @override
  String get name => _providerName;

  @override
  bool canHandle(ImageGenModelSpec spec) =>
      _currentHost != ImageGenHost.web &&
      spec.files.any((f) {
        final name = f.filename.toLowerCase();
        return name.endsWith('.gguf') || name.endsWith('.safetensors');
      });

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) async {
    if (threads < 0) {
      throw ArgumentError.value(
        threads,
        'threads',
        'is 0 (the runtime chooses) or more',
      );
    }
    final host = _currentHost;
    final requested = config.preferredBackend;
    final device = _deviceFor(requested, host);
    final model = _modelOf(spec, files);
    final ImageEngine engine;
    try {
      engine = await (_loader ?? loadLlamadartImageEngine)(
        model,
        llama.ImageModelParams(device: device, threads: threads),
      );
    } catch (e, st) {
      Error.throwWithStackTrace(imageGenError(e), st);
    }
    final backend = engine.backendName.toUpperCase() == 'CPU'
        ? PreferredBackend.cpu
        : PreferredBackend.gpu;
    if (requested != null && requested != backend) {
      final refusal = ImageGenUnsupportedException(
        '${spec.name}: ${requested.name} was asked for, and llamadart loaded '
        'it on ${engine.backendName}.',
      );
      try {
        await engine.dispose();
      } catch (e, st) {
        // ignore: avoid_print
        print(
          '[flutter_edge_ai_llama] WARNING: ${spec.name}: freeing the '
          'refused model failed: $e\n$st',
        );
      }
      throw refusal;
    }
    return _LlamaImageGenerator(
      spec,
      engine,
      backend,
      cancelRunsToEnd: (_cancelRunsToEnd ?? imageCancelRunsToEnd)(),
    );
  }
}

/// The device to load on: an explicit backend as asked, refused where it has
/// not run; unset is what has run on the host.
llama.ComputeDevice _deviceFor(PreferredBackend? backend, ImageGenHost host) {
  if (host == ImageGenHost.web) {
    throw const ImageGenUnsupportedException(
      'Image generation through llamadart does not run on the web.',
    );
  }
  return switch (backend) {
    PreferredBackend.npu => throw const ImageGenUnsupportedException(
      'llamadart generates images on the CPU or a GPU, not an NPU.',
    ),
    PreferredBackend.gpu when !host.gpuHasRun =>
      throw ImageGenUnsupportedException(
        'Image generation on the GPU has not run on ${host.label} yet; use '
        'PreferredBackend.cpu.',
      ),
    PreferredBackend.gpu => llama.ComputeDevice.gpu,
    PreferredBackend.cpu => llama.ComputeDevice.cpu,
    null =>
      host.unsetChoosesDevice
          ? llama.ComputeDevice.auto
          : llama.ComputeDevice.cpu,
  };
}

/// The llamadart model of [spec]: its first file the main one, the others
/// components, each in its recorded role (llamadart's `ImageModelRole`
/// name) or detected from its header.
llama.ImageGenerationModel _modelOf(
  ImageGenModelSpec spec,
  InstallationFiles files,
) {
  llama.ModelSource source(ImageGenModelFile f) =>
      llama.ModelSource.path(files.path(f.filename));
  final [main, ...rest] = spec.files;
  return llama.ImageGenerationModel(
    source(main),
    role: _roleOf(main),
    components: [
      for (final f in rest)
        switch (_roleOf(f)) {
          final role? => llama.ImageModelComponent(source(f), role: role),
          null => llama.ImageModelComponent.auto(source(f)),
        },
    ],
  );
}

llama.ImageModelRole? _roleOf(ImageGenModelFile file) {
  final role = file.role;
  if (role == null) return null;
  final known = llama.ImageModelRole.values.asNameMap();
  return known[role.name] ??
      (throw ImageGenUnsupportedException(
        '${file.filename}: llamadart has no role "${role.name}"; it knows '
        '${known.keys.join(', ')}. Leave the role null to have it read '
        'from the file.',
      ));
}

final class _LlamaImageGenerator extends ImageGenerator {
  _LlamaImageGenerator(
    this.spec,
    this._engine,
    this.activeBackend, {
    required this.cancelRunsToEnd,
  });

  @override
  final ImageGenModelSpec spec;

  final ImageEngine _engine;

  @override
  final PreferredBackend activeBackend;

  /// A cancel lets the running image finish and discards it, instead of
  /// stopping llamadart (see [imageCancelRunsToEnd]).
  final bool cancelRunsToEnd;

  @override
  String? get activeDevice => _engine.backendName;

  @override
  Future<void> closeModel() => _engine.dispose();

  @override
  Future<void> warmUpEngine() async {
    try {
      await _engine.warmUp();
    } catch (e, st) {
      Error.throwWithStackTrace(imageGenError(e), st);
    }
  }

  @override
  ImageGenerationTask runGeneration(ImageRequest request) {
    if (request is! TextToImageRequest) {
      throw ImageGenUnsupportedException(
        '${spec.name}: llamadart generates images from text only, not from a '
        '${request.runtimeType}.',
      );
    }
    final text = request;
    final progress = StreamController<ImageGenerationProgress>();
    final result = Completer<List<GeneratedImage>>();
    ImageEngineTask? running;
    var cancelled = false;

    Future<void> run() async {
      try {
        final task = await _engine.generate(
          llama.ImageGenerationRequest(
            prompt: text.prompt,
            negativePrompt: text.negativePrompt ?? '',
            width: text.width,
            height: text.height,
            steps: text.steps,
            guidanceScale: text.guidanceScale,
            seed: text.seed,
            count: text.count ?? 1,
          ),
        );
        running = task;
        if (cancelled && !cancelRunsToEnd) task.cancel();
        final eventsEnded = Completer<void>();
        task.events.listen(onDone: eventsEnded.complete, (event) {
          if (event is! llama.ImageGenerationProgressEvent) return;
          final phase = switch (event.phase) {
            // Never sent for a loaded model: the load is the generator's.
            llama.ImageGenerationPhase.loading => null,
            llama.ImageGenerationPhase.encodingPrompt =>
              ImageGenerationPhase.encodingPrompt,
            llama.ImageGenerationPhase.sampling =>
              ImageGenerationPhase.sampling,
            llama.ImageGenerationPhase.decoding =>
              ImageGenerationPhase.decoding,
          };
          if (phase != null && !cancelled && !progress.isClosed) {
            progress.add(
              ImageGenerationProgress(
                phase,
                step: event.step,
                steps: event.steps,
              ),
            );
          }
        });
        // llamadart closes `events` as it completes `done`: wait for the
        // close too, or the events still queued are lost.
        final completion = await task.done;
        await eventsEnded.future;
        if (cancelled && cancelRunsToEnd) {
          // Asked to stop: whatever the image's end, it is discarded. A
          // failure would be hidden behind the cancel, so say it.
          if (completion.state == llama.ImageGenerationCompletionState.failed) {
            // ignore: avoid_print
            print(
              '[flutter_edge_ai_llama] WARNING: ${spec.name}: a cancelled '
              'image generation failed: ${completion.error}',
            );
          }
          throw const ImageGenCancelledException();
        }
        switch (completion.state) {
          case llama.ImageGenerationCompletionState.completed:
            result.complete(_imagesOf(completion.result!));
          // llamadart's completion carries no stack: this one says where
          // the generation was waited for.
          case llama.ImageGenerationCompletionState.cancelled:
            result.completeError(
              const ImageGenCancelledException(),
              StackTrace.current,
            );
          case llama.ImageGenerationCompletionState.failed:
            result.completeError(
              imageGenError(completion.error!),
              StackTrace.current,
            );
        }
      } catch (e, st) {
        if (!result.isCompleted) result.completeError(imageGenError(e), st);
      } finally {
        // Not awaited: with nobody listening a close never completes.
        unawaited(progress.close());
      }
    }

    unawaited(run());
    return ImageGenerationTask(
      progress: progress.stream,
      result: result.future,
      cancel: () async {
        cancelled = true;
        if (!cancelRunsToEnd) running?.cancel();
        await result.future.then((_) {}, onError: (_) {});
      },
    );
  }

  /// llamadart's images as core's: image i of a batch was made with
  /// `seed + i`; each reports the whole batch's time.
  List<GeneratedImage> _imagesOf(llama.ImageGenerationResult result) => [
    for (final (i, image) in result.images.indexed)
      GeneratedImage(
        width: image.width,
        height: image.height,
        format: switch (image.channels) {
          3 => ImagePixelFormat.rgb8,
          4 => ImagePixelFormat.rgba8,
          final n => throw ImageGenException(
            '${spec.name}: llamadart returned an image of $n channels.',
          ),
        },
        pixels: image.pixels,
        seed: result.seed + i,
        elapsed: result.elapsed,
        backend: activeBackend,
      ),
  ];
}

/// A provider that loads through [loader] on [host]: for tests, which have
/// no native image runtime.
@visibleForTesting
LlamaImageGeneratorProvider createLlamaImageGeneratorProviderForTest({
  required ImageEngineLoader loader,
  required ImageGenHost host,
  int threads = 0,
  bool cancelRunsToEnd = false,
}) => LlamaImageGeneratorProvider._(
  loader,
  () => host,
  () => cancelRunsToEnd,
  threads: threads,
);
