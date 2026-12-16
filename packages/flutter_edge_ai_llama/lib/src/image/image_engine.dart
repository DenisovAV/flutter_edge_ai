import 'package:llamadart/llamadart.dart' as llama;

/// A loaded llamadart image model, as the generator uses it. Src-only: a
/// seam so tests can run the generator without the native runtime
/// (llamadart's own driver override is not exported).
abstract interface class ImageEngine {
  /// llamadart's backend name: `CPU`, `Vulkan0`, `MTL0`.
  String get backendName;

  /// Starts a generation. Fails with llamadart's errors before it starts
  /// (an invalid request, a disposed engine).
  Future<ImageEngineTask> generate(llama.ImageGenerationRequest request);

  /// Compiles what a first generation would (a no-op on the CPU).
  Future<void> warmUp();

  /// Frees the model.
  Future<void> dispose();
}

/// One running generation: llamadart's [llama.ImageGenerationTask], whose
/// constructor is private.
abstract interface class ImageEngineTask {
  /// Progress, then one final event; never an error.
  Stream<llama.ImageGenerationEvent> get events;

  /// How it ended; never an error.
  Future<llama.ImageGenerationCompletion> get done;

  /// Asks it to stop; safe to repeat.
  void cancel();
}

/// Loads [model] with [params]. Fails with llamadart's errors.
typedef ImageEngineLoader =
    Future<ImageEngine> Function(
      llama.ImageGenerationModel model,
      llama.ImageModelParams params,
    );

/// The real loader: `ImageGenerationEngine.load`.
Future<ImageEngine> loadLlamadartImageEngine(
  llama.ImageGenerationModel model,
  llama.ImageModelParams params,
) async {
  final engine = await llama.ImageGenerationEngine.load(model, params: params);
  final name = (await engine.capabilities).backendName;
  if (name == null) {
    // A loaded engine always names its backend in llamadart 0.30.0; without
    // one, where it runs cannot be told.
    await engine.dispose();
    throw llama.LlamaStateException(
      'llamadart loaded the image model without naming its backend.',
    );
  }
  return _LlamadartImageEngine(engine, name);
}

final class _LlamadartImageEngine implements ImageEngine {
  _LlamadartImageEngine(this._engine, this.backendName);

  final llama.ImageGenerationEngine _engine;

  @override
  final String backendName;

  @override
  Future<ImageEngineTask> generate(
    llama.ImageGenerationRequest request,
  ) async => _LlamadartTask(await _engine.generate(request));

  @override
  Future<void> warmUp() => _engine.warmUp();

  @override
  Future<void> dispose() => _engine.dispose();
}

final class _LlamadartTask implements ImageEngineTask {
  _LlamadartTask(this._task);

  final llama.ImageGenerationTask _task;

  @override
  Stream<llama.ImageGenerationEvent> get events => _task.events;

  @override
  Future<llama.ImageGenerationCompletion> get done => _task.done;

  @override
  void cancel() => _task.cancel();
}
