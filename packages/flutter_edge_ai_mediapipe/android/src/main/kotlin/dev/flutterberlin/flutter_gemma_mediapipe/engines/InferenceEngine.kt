package dev.flutterberlin.flutter_gemma_mediapipe.engines

/**
 * Abstraction for inference engines (MediaPipe, LiteRT-LM, future engines).
 *
 * Lifecycle:
 * 1. initialize(config) - Load model, setup backend
 * 2. createSession(config) - Create conversation/session
 * 3. close() - Release resources
 */
interface InferenceEngine {
    /** Whether engine has been initialized successfully */
    val isInitialized: Boolean

    /** Engine capabilities (vision, audio, function calls) */
    val capabilities: EngineCapabilities

    /**
     * Initialize engine with model file.
     * MUST be called on background thread (can take 10+ seconds).
     */
    suspend fun initialize(config: EngineConfig)

    /**
     * Create a new inference session.
     * Throws IllegalStateException if engine not initialized.
     */
    fun createSession(config: SessionConfig): InferenceSession

    /** Release all resources */
    fun close()

    /** Blocks, after [close], until what it could not free at once is freed;
     *  throws if that does not happen. */
    fun awaitClosed() = Unit
}

/**
 * Engine capabilities descriptor.
 */
data class EngineCapabilities(
    val supportsVision: Boolean = false,
    val supportsAudio: Boolean = false,
    val supportsFunctionCalls: Boolean = false,
    val supportsStreaming: Boolean = true,
    val supportsTokenCounting: Boolean = false,
    val maxTokenLimit: Int = 2048,
)
