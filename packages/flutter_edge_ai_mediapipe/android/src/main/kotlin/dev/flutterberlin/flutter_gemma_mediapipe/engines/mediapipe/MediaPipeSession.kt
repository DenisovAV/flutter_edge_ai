package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import android.graphics.BitmapFactory
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.tasks.genai.llminference.GraphOptions
import com.google.mediapipe.tasks.genai.llminference.LlmInference
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import android.util.Log
import dev.flutterberlin.flutter_gemma_mediapipe.engines.*
import kotlinx.coroutines.flow.MutableSharedFlow

/**
 * Adapter wrapping MediaPipe LlmInferenceSession.
 *
 * Direct pass-through to existing MediaPipe implementation, except for a turn
 * the context window refuses (see [ContextOverflowException]): MediaPipe
 * leaves the refused chunk pending, which kills the session ("Graph has
 * errors"), and it does not report the refusal in any one way — the async call
 * either throws `OUT_OF_RANGE` or settles with no text, depending on whether
 * the predict started before the graph rejected the chunk.
 *
 * So the session keeps a clone taken before the turn's first input, and puts
 * that clone back when a turn is refused: the history is the one the clone
 * carried, and the refused input is not in it. `cloneSession()` is cheap (about
 * a millisecond and 0.2 MB on the Qwen2.5-0.5B task), which is what makes a
 * clone per turn affordable.
 *
 * A clone carries the session's context at the moment it is taken, which is
 * what the restore relies on: MediaPipe documents `cloneSession()` as "you can
 * continue prompting the LLM from where you left off using the cloned
 * session". So the clone has to be retaken every turn, from the session as the
 * previous turn left it ([turnSettled]); a clone kept from an earlier turn
 * restores an older conversation, and the first refusal throws away every turn
 * since.
 */
class MediaPipeSession internal constructor(
    config: SessionConfig,
    private val resultFlow: MutableSharedFlow<Pair<String, Boolean>>,
    private val errorFlow: MutableSharedFlow<Throwable>,
    initialSession: LlmInferenceSession,
) : InferenceSession {

    /** The engine's session, built from the model and the options [config]
     *  describes. */
    constructor(
        llmInference: LlmInference,
        config: SessionConfig,
        resultFlow: MutableSharedFlow<Pair<String, Boolean>>,
        errorFlow: MutableSharedFlow<Throwable>,
    ) : this(
        config,
        resultFlow,
        errorFlow,
        LlmInferenceSession.createFromOptions(llmInference, buildOptions(config)),
    )

    companion object {
        private const val TAG = "MediaPipeSession"

        /** How MediaPipe words a refused input, in the message it throws. */
        private const val OVERFLOW_MARKER = "Input is too long"

        private fun buildOptions(
            config: SessionConfig
        ): LlmInferenceSession.LlmInferenceSessionOptions {
            val sessionOptionsBuilder = LlmInferenceSession.LlmInferenceSessionOptions.builder()
                .setTemperature(config.temperature)
                .setRandomSeed(config.randomSeed)
                .setTopK(config.topK)
                .apply {
                    config.topP?.let { setTopP(it) }
                    config.loraPath?.let { setLoraPath(it) }
                    // Set GraphOptions for vision and/or audio modality
                    val enableVision = config.enableVisionModality
                    val enableAudio = config.enableAudioModality
                    if (enableVision != null || enableAudio != null) {
                        val graphOptionsBuilder = GraphOptions.builder()
                        enableVision?.let { graphOptionsBuilder.setEnableVisionModality(it) }
                        enableAudio?.let { graphOptionsBuilder.setEnableAudioModality(it) }
                        setGraphOptions(graphOptionsBuilder.build())
                    }
                }
            return sessionOptionsBuilder.build()
        }
    }

    /** Guards [session], [snapshot] and [snapshotStale]: the refusal is found
     *  on MediaPipe's callback thread while the next turn's input arrives on
     *  the platform thread, so the swap and the adds have to exclude each
     *  other. [ReleaseGate] does not do that: it counts generations so a
     *  release can wait, and the chunk adds never take it. */
    private val sessionLock = Any()

    private var session: LlmInferenceSession = initialSession

    /** What the session held before the turn in progress, or null when the
     *  clone could not be taken (a dead session from an earlier failure). */
    private var snapshot: LlmInferenceSession? = null

    /** True when the next input is the first of a turn and the snapshot has to
     *  be taken before it. */
    private var snapshotStale = true

    init {
        if (config.enableThinking) {
            Log.w(TAG, "enableThinking=true is not supported by MediaPipe engine. " +
                "Use LiteRT-LM (.litertlm) models for thinking mode.")
        }
    }

    override fun addQueryChunk(prompt: String) {
        synchronized(sessionLock) { sessionForTurn().addQueryChunk(prompt) }
    }

    override fun addImage(imageBytes: ByteArray) {
        val bitmap = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size)
            ?: throw IllegalArgumentException("Failed to decode image bytes")
        val mpImage = BitmapImageBuilder(bitmap).build()
        synchronized(sessionLock) { sessionForTurn().addImage(mpImage) }
    }

    override fun addAudio(audioBytes: ByteArray) {
        synchronized(sessionLock) { sessionForTurn().addAudio(audioBytes) }
    }

    override fun generateResponse(): String {
        val live = synchronized(sessionLock) { session }
        return try {
            val text = live.generateResponse()
                ?: throw RuntimeException("MediaPipe returned null response")
            turnSettled()
            text
        } catch (e: Exception) {
            // Only a refusal that could be undone is a context limit: without
            // a snapshot the session stays as it is, and the turn keeps the
            // engine's own error rather than telling Dart to carry on.
            if (isOverflow(e) && restoreAfterRefusal()) {
                val refusal = overflow(e)
                errorFlow.tryEmit(refusal)
                throw refusal
            }
            Log.e(TAG, "Error generating response", e)
            // The turn is over however it ended, so the next input has to
            // clone the session again rather than reuse this turn's snapshot.
            turnSettled()
            errorFlow.tryEmit(e)
            throw e
        }
    }

    override fun generateResponseAsync(onSettled: () -> Unit) {
        startAsync(onSettled = onSettled, onRefusal = { errorFlow.tryEmit(it) }) { result, done ->
            if (result != null) {
                resultFlow.tryEmit(result to done)
            } else if (done) {
                resultFlow.tryEmit("" to true)
            }
        }
    }

    /**
     * Multi-session streaming: drive the callback directly instead of the
     * shared [resultFlow], so the plugin can tag each chunk with its
     * sessionId and demux on the Dart side. Bypasses the SharedFlow entirely
     * — the legacy singleton path ([generateResponseAsync]) is untouched.
     *
     * [onRefusal] carries a turn the context window refused: the session has
     * already been put back to what it held before the turn by then, so the
     * platform layer only has to tell Dart which turn ended that way.
     */
    fun generateResponseAsyncTagged(
        onResult: (String, Boolean) -> Unit,
        onSettled: () -> Unit = {},
        onRefusal: (Throwable) -> Unit = {},
    ) {
        startAsync(onSettled = onSettled, onRefusal = onRefusal) { result, done ->
            if (result != null) {
                onResult(result, done)
            } else if (done) {
                onResult("", true)
            }
        }
    }

    // MediaPipe completes the returned future however the generation ends,
    // including a failure that never reports done, so it is what tells
    // [onSettled] the native call is over. A turn that ends without a single
    // token is the other half of the refusal race: the future says nothing
    // about it, so the session is asked whether it is still usable.
    private fun startAsync(
        onSettled: () -> Unit,
        onRefusal: (Throwable) -> Unit,
        listener: ProgressListener<String>,
    ) {
        var wroteText = false
        val recording = object : ProgressListener<String> {
            override fun run(result: String?, done: Boolean) {
                if (!result.isNullOrEmpty()) wroteText = true
                listener.run(result, done)
            }
        }

        val future = try {
            synchronized(sessionLock) { session }.generateResponseAsync(recording)
        } catch (e: Exception) {
            if (isOverflow(e) && restoreAfterRefusal()) {
                onSettled()
                onRefusal(overflow(e))
                return
            }
            turnSettled()
            onSettled()
            throw e
        }

        future.addListener({
            if (!wroteText && !isSessionAlive() && restoreAfterRefusal()) {
                onRefusal(overflow(null))
            }
            turnSettled()
            onSettled()
        }, { it.run() })
    }

    /**
     * The session this turn's input goes to, with the snapshot taken before
     * the first input of the turn. A clone that cannot be taken leaves
     * [snapshot] null, and a refusal then has nothing to restore: the turn
     * keeps its plain error and the session stays as it is.
     */
    private fun sessionForTurn(): LlmInferenceSession {
        if (snapshotStale) {
            runCatching { snapshot?.close() }
            snapshot = try {
                session.cloneSession()
            } catch (e: Exception) {
                Log.w(TAG, "Could not clone the session before the turn", e)
                null
            }
            snapshotStale = false
        }
        return session
    }

    /** Whether the session can still take input: a clone is the cheapest call
     *  that answers it, and it is the one a dead session throws on. A dead
     *  session is the refusal this class expects, not a fault to log: the turn
     *  is reported as a context limit, which is what the caller acts on. */
    private fun isSessionAlive(): Boolean = try {
        synchronized(sessionLock) { session.cloneSession() }.close()
        true
    } catch (e: Exception) {
        false
    }

    /**
     * A turn is over: the next input starts a new one, and the snapshot it
     * restores to has to be the session as this turn left it. Taking the clone
     * here would be the same thing, but the next input is the only point that
     * knows a turn has really started, so the flag is set and the clone is left
     * to [sessionForTurn].
     */
    private fun turnSettled() {
        synchronized(sessionLock) { snapshotStale = true }
    }

    /** Puts the session back to the snapshot taken before the refused turn and
     *  closes the dead one. Returns whether there was a snapshot to go back
     *  to. */
    private fun restoreAfterRefusal(): Boolean = synchronized(sessionLock) {
        val restore = snapshot ?: return@synchronized false
        runCatching { session.close() }
        session = restore
        snapshot = null
        snapshotStale = true
        true
    }

    private fun isOverflow(e: Exception): Boolean =
        e.message?.contains(OVERFLOW_MARKER) == true

    private fun overflow(cause: Exception?): ContextOverflowException =
        ContextOverflowException(
            cause?.message ?: "The input did not fit the context window"
        )

    override fun sizeInTokens(prompt: String): Int {
        return synchronized(sessionLock) { session }.sizeInTokens(prompt)
    }

    override fun cancelGeneration() {
        try {
            synchronized(sessionLock) { session }.cancelGenerateResponseAsync()
        } catch (e: Exception) {
            Log.w(TAG, "cancelGeneration failed", e)
        }
    }

    override fun close() {
        synchronized(sessionLock) {
            runCatching { snapshot?.close() }
            snapshot = null
            session.close()
        }
    }
}
