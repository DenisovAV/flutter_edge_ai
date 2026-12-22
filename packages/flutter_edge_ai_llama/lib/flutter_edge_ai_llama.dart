/// GGUF inference and embedding connector for Flutter Edge AI.
///
/// Register [LlamaEngineProvider] and use core's model/chat/session contracts.
library;

export 'src/llama_engine_provider.dart'
    show LlamaEngineProvider, LlamaHexagonAssetsDir, LlamaProjectorResolver;

export 'src/llama_embedding_backend.dart' show LlamaEmbeddingBackend;

export 'src/image/llama_image_generator_provider.dart'
    show LlamaImageGeneratorProvider;
