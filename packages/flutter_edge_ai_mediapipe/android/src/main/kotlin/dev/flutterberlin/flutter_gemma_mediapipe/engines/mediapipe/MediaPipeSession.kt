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
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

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
 *
 * Nothing that clones or closes runs on a MediaPipe thread: the callbacks come
 * back on MediaPipe's own thread, where a clone never returns and a close can
 * delete a session under the call that is using it. [SessionGate.worker] owns
 * that work, and [SessionGate.awaitIdle] keeps a clone away from a generation
 * another session of the same engine is running.
 */
class MediaPipeSession internal constructor(
    config: SessionConfig,
    private val resultFlow: MutableSharedFlow<Pair<String, Boolean>>,
    private val errorFlow: MutableSharedFlow<Throwable>,
    initialSession: LlmInferenceSession,
    private val gate: SessionGate,
) : InferenceSession {

    /** The engine's session, built from the model and the options [config]
     *  describes. */
    constructor(
        llmInference: LlmInference,
        config: SessionConfig,
        resultFlow: MutableSharedFlow<Pair<String, Boolean>>,
        errorFlow: MutableSharedFlow<Throwable>,
        gate: SessionGate,
    ) : this(
        config,
        resultFlow,
        errorFlow,
        LlmInferenceSession.createFromOptions(llmInference, buildOptions(config)),
        gate,
    )

    companion object {
        private const val TAG = "MediaPipeSession"

        /** How MediaPipe words a refused input, in the message it throws. */
        private const val OVERFLOW_MARKER = "Input is too long"

        /** The other half of a refusal: the graph reports it as OUT_OF_RANGE. */
        private const val OVERFLOW_STATUS = "OUT_OF_RANGE"

        /** How MediaPipe words a clone taken while a generation runs. */
        private const val BUSY_MARKER = "Previous invocation still processing"

        /** How long a snapshot waits for another session's generation. A
         *  second session's input blocks behind the first one, and a long
         *  reply takes as long as it takes. */
        private const val SNAPSHOT_WAIT_MS = 120_000L

        /** How long the work after a turn waits for MediaPipe's done, which
         *  0.10.35 reports after it sets the future. */
        private const val DONE_WAIT_MS = 5_000L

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
     *  on our worker while the next turn's input arrives on the platform
     *  thread, so the swap and the adds have to exclude each other.
     *  [ReleaseGate] does not do that: it counts generations so a release can
     *  wait, and the chunk adds never take it. */
    private val sessionLock = Any()

    private var session: LlmInferenceSession = initialSession

    /** What the session held before the turn in progress, or null when the
     *  clone could not be taken (a dead session from an earlier failure). */
    private var snapshot: LlmInferenceSession? = null

    /** True when the next input is the first of a turn and the snapshot has to
     *  be taken before it. */
    private var snapshotStale = true

    /** A refusal that arrived before the legacy lane's error flow had a
     *  collector, sent by [flushPendingError]. */
    private val pendingLegacyError = AtomicReference<Throwable?>(null)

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

    /**
     * The blocking call MediaPipe offers is `predictSync`, which aborts the
     * process on a refused input (`NewByteArray` with a pending exception, then
     * SIGABRT) before any of this code runs. The async call plus a wait on our
     * own thread reports the same refusal instead, so that is what this is.
     */
    override fun generateResponse(): String {
        val text = StringBuilder()
        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        startAsync(
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        ) { result, _ ->
            if (result != null) text.append(result)
        }
        settled.await()
        refusal.get()?.let { throw it }
        return text.toString()
    }

    override fun generateResponseAsync(onSettled: () -> Unit) {
        startAsync(onSettled = onSettled, onRefusal = { emitLegacyError(it) }) { result, done ->
            if (result != null) {
                resultFlow.tryEmit(result to done)
            } else if (done) {
                resultFlow.tryEmit("" to true)
            }
        }
    }

    /**
     * The legacy lane's error flow has no replay, and a refusal can arrive
     * before Dart has subscribed to it: the turn then ends with no event at
     * all (#882, measured at 1 run in 7). It is kept until a collector is
     * there, and [flushPendingError] sends it from the stream handler.
     */
    private fun emitLegacyError(error: Throwable) {
        if (errorFlow.subscriptionCount.value > 0) {
            errorFlow.tryEmit(error)
        } else {
            pendingLegacyError.set(error)
        }
    }

    /** Sends a refusal that arrived before the legacy flow had a collector. */
    fun flushPendingError() {
        val error = pendingLegacyError.getAndSet(null) ?: return
        errorFlow.tryEmit(error)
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
    // about it, so the session is asked whether it is still usable — on our
    // worker, never on the thread the callback arrived on.
    private fun startAsync(
        onSettled: () -> Unit,
        onRefusal: (Throwable) -> Unit,
        listener: ProgressListener<String>,
    ) {
        val wroteText = AtomicBoolean(false)
        val doneForwarded = AtomicBoolean(false)
        val doneArrived = CountDownLatch(1)
        val recording = object : ProgressListener<String> {
            override fun run(result: String?, done: Boolean) {
                if (!result.isNullOrEmpty()) {
                    wroteText.set(true)
                    if (done) doneForwarded.set(true)
                    listener.run(result, done)
                } else if (!done) {
                    listener.run(result, done)
                }
                // A done with no text is held back: it can still be a turn the
                // window refused. The worker sends it once it has decided.
                if (done) doneArrived.countDown()
            }
        }

        gate.begin()
        val future = try {
            synchronized(sessionLock) { session }.generateResponseAsync(recording)
        } catch (e: Exception) {
            gate.end()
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
            // MediaPipe's callback thread. Only bookkeeping happens here; the
            // probe, the restore and the clone run on the worker.
            gate.worker.execute {
                // This generation is over, so the gate can let the next clone
                // through; the probe itself waits for other sessions.
                gate.end()
                try {
                    // 0.10.35 sets the future and only then reports done, so a
                    // decision taken here can miss it: every thread idle, the
                    // text streamed, and the turn never ends in Dart. Wait for
                    // both before deciding what the turn was.
                    doneArrived.await(DONE_WAIT_MS, TimeUnit.MILLISECONDS)
                    val refused = !wroteText.get() && !isSessionAlive() && restoreAfterRefusal()
                    if (refused) {
                        onRefusal(overflow(null))
                    } else if (!doneForwarded.get()) {
                        // A turn that wrote text can still end with a done that
                        // carries none: the caller needs that end either way.
                        doneForwarded.set(true)
                        listener.run("", true)
                    }
                    turnSettled()
                } catch (e: Exception) {
                    Log.e(TAG, "Work after the turn failed", e)
                    if (!doneForwarded.getAndSet(true)) listener.run("", true)
                } finally {
                    onSettled()
                }
            }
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
            snapshot?.let { old ->
                if (gate.awaitIdle(SNAPSHOT_WAIT_MS)) {
                    runCatching { old.close() }
                        .onFailure { Log.w(TAG, "Could not close the previous snapshot", it) }
                } else {
                    Log.w(TAG, "The engine is busy; the previous snapshot stays open")
                }
            }
            snapshot = cloneWhenIdle()
            snapshotStale = false
        }
        return session
    }

    /**
     * A clone taken while another session of this engine generates throws
     * "Previous invocation still processing" and leaks the session it made, so
     * the snapshot waits for the engine to be idle first, and tries once more
     * if a generation started in between.
     */
    private fun cloneWhenIdle(): LlmInferenceSession? {
        repeat(2) { attempt ->
            if (!gate.awaitIdle(SNAPSHOT_WAIT_MS)) {
                Log.w(TAG, "Another session was still generating; the snapshot may fail")
            }
            try {
                return session.cloneSession()
            } catch (e: Exception) {
                if (e.message?.contains(BUSY_MARKER) == true && attempt == 0) {
                    Log.w(TAG, "The engine started generating again; retrying the snapshot", e)
                } else {
                    Log.w(TAG, "Could not clone the session before the turn", e)
                    return null
                }
            }
        }
        return null
    }

    /**
     * Whether the session can still take input: a clone is the cheapest call
     * that answers it, and it is the one a dead session throws on. A clone
     * that fails because another session is generating says nothing about this
     * one, so the answer waits for the engine to be idle first. A dead session
     * is the refusal this class expects, not a fault to log: the turn is
     * reported as a context limit, which is what the caller acts on.
     */
    private fun isSessionAlive(): Boolean {
        if (!gate.awaitIdle(SNAPSHOT_WAIT_MS)) {
            Log.w(TAG, "Could not tell whether the session is alive: the engine is busy")
            return true
        }
        return try {
            synchronized(sessionLock) { session.cloneSession() }.close()
            true
        } catch (e: Exception) {
            // Only a refused session is dead: it throws OUT_OF_RANGE. A clone
            // that fails for any other reason ("Previous invocation still
            // processing", the RET_CHECK race in llm_resource_manager) says the
            // engine is busy, and calling that a context limit would be wrong.
            if (isOverflow(e)) {
                false
            } else {
                Log.w(TAG, "The session could not be cloned; treating it as alive", e)
                true
            }
        }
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
     *  to. Runs on the worker: a close on MediaPipe's callback thread can
     *  delete the session under the call that reported the refusal. */
    private fun restoreAfterRefusal(): Boolean = synchronized(sessionLock) {
        val restore = snapshot ?: return@synchronized false
        runCatching { session.close() }
            .onFailure { Log.w(TAG, "Could not close the refused session", it) }
        session = restore
        snapshot = null
        snapshotStale = true
        true
    }

    /**
     * A refused input is the one failure this class turns into a context
     * limit. MediaPipe says it with `OUT_OF_RANGE`, or with "Input is too
     * long"; anything else (a clone that raced a generation, a decode error)
     * is the engine's own error and stays one.
     */
    private fun isOverflow(e: Exception): Boolean {
        val message = e.message ?: return false
        return message.contains(OVERFLOW_STATUS) || message.contains(OVERFLOW_MARKER)
    }

    private fun overflow(cause: Exception?): ContextOverflowException =
        ContextOverflowException(
            cause?.message ?: "The input did not fit the context window",
            cause,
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
            snapshot?.let { old ->
                runCatching { old.close() }.onFailure { Log.w(TAG, "Could not close the snapshot", it) }
            }
            snapshot = null
            session.close()
        }
    }
}
