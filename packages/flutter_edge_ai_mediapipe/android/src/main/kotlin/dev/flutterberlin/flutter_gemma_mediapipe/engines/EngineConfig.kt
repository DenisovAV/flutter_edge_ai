package dev.flutterberlin.flutter_gemma_mediapipe.engines

import dev.flutterberlin.flutter_gemma_mediapipe.PreferredBackend

/**
 * Engine initialization configuration.
 */
data class EngineConfig(
    val modelPath: String,
    val maxTokens: Int,
    val supportedLoraRanks: List<Int>? = null,
    val preferredBackend: PreferredBackend? = null,
    val maxNumImages: Int? = null,
    val supportAudio: Boolean? = null,
)

/**
 * Session-level configuration (sampling parameters).
 */
data class SessionConfig(
    val temperature: Float = 1.0f,
    val randomSeed: Int = 0,
    val topK: Int = 40,
    val topP: Float? = null,
    val loraPath: String? = null,
    val enableVisionModality: Boolean? = null,
    val enableAudioModality: Boolean? = null,
    val systemInstruction: String? = null,
    val enableThinking: Boolean = false,
)
