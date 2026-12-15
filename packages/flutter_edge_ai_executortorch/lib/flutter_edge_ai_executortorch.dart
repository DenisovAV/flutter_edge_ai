/// Meta ExecuTorch inference for Flutter Edge AI.
///
/// Registers a `.pte` engine (`ModelFileType.pte`) with
/// `FlutterEdgeAi.initialize(inferenceEngines: [ExecuTorchEngineProvider()])`.
/// Models are Llama 3.2 1B/3B ExecuTorch exports (and other text programs)
/// run through Meta's ExecuTorch Android runtime
/// (`org.pytorch:executorch-android`), which the consuming app pins as a
/// Gradle dependency — see the package README.
///
/// Android only today: the runtime ships as an Android AAR. Declare the model
/// with `fileType: ModelFileType.pte`; this engine applies the chat template
/// itself (Llama 3 format), so messages reach it raw.
library;

export 'src/executortorch_channel.dart'
    show
        ExecuTorchBackend,
        ExecuTorchLoadReport,
        ExecuTorchTurnEvent,
        ExecuTorchTurnParams,
        ExecuTorchPlatform,
        methodChannelExecuTorchPlatform;
export 'src/executortorch_model.dart' show ExecuTorchInferenceModel;
export 'src/executortorch_provider.dart' show ExecuTorchEngineProvider;
export 'src/executortorch_session.dart' show ExecuTorchSession, ExecuTorchTurnException;
export 'src/llama_chat_template.dart'
    show renderLlamaChatTemplate, estimateTokens;
