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
import kotlinx.coroutines.flow.first
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutionException
import java.util.concurrent.RejectedExecutionException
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
 * So every turn runs on a clone of the session as the last turn left it,
 * taken at the turn's first input, and the session it was cloned from is kept
 * as the snapshot: when a turn is refused, the dead clone is closed and the
 * snapshot becomes the live session again. The history is the one the snapshot
 * carried, and the refused input is not in it. `cloneSession()` is cheap
 * (about a millisecond and 0.2 MB on the Qwen2.5-0.5B task), which is what
 * makes a clone per turn affordable. MediaPipe documents `cloneSession()` as
 * "you can continue prompting the LLM from where you left off using the cloned
 * session", so the clone is retaken every turn; a clone kept from an earlier
 * turn restores an older conversation, and the first refusal throws away every
 * turn since. It is also what keeps a turn that decoded into the window limit
 * from wedging the engine (see [refreshSnapshot]).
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
    /** How long an input, or the check after a silent turn, waits for another
     *  session's generation. Only a test changes it. */
    private val snapshotWaitMs: Long = SNAPSHOT_WAIT_MS,
    /** Sends a cancel held until the first partial result; only a test
     *  changes it. */
    cancelLater: java.util.concurrent.Executor? = null,
) : InferenceSession {

    private val heldCancel = if (cancelLater == null) {
        HeldCancel(::cancelNow, dropped = ::idleCancel)
    } else {
        HeldCancel(::cancelNow, cancelLater, ::idleCancel)
    }

    private fun idleCancel() {
        if (Log.isLoggable(TAG, Log.DEBUG)) {
            Log.d(TAG, "A stop with no generation running stops nothing; not sent")
        }
    }

    /** The engine's session, built from the model and the options [config]
     *  describes. */
    internal constructor(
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

        /** A pause before a count that met a new generation waits again, so
         *  the retry never spins if MediaPipe's lock and the gate disagree. */
        private const val BUSY_RETRY_MS = 10L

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

    /** Set by [close]; no input is taken after it. Written under
     *  [sessionLock]; read without it by a count's wait. */
    @Volatile
    private var closed = false

    /** True when the next input is the first of a turn and the snapshot has to
     *  be taken before it. */
    @Volatile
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
        onTurnSession { it.addQueryChunk(prompt) }
    }

    override fun addImage(imageBytes: ByteArray) {
        val bitmap = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size)
            ?: throw IllegalArgumentException("Failed to decode image bytes")
        val mpImage = BitmapImageBuilder(bitmap).build()
        onTurnSession { it.addImage(mpImage) }
    }

    override fun addAudio(audioBytes: ByteArray) {
        onTurnSession { it.addAudio(audioBytes) }
    }

    /**
     * The blocking call MediaPipe offers is `predictSync`, which aborts the
     * process on a refused input (`NewByteArray` with a pending exception, then
     * SIGABRT) before any of this code runs. The async call plus a wait on our
     * own thread reports the same refusal instead, so that is what this is.
     */
    override fun generateResponse(): String = generateResponse(null)

    /**
     * A generation is about to start. From here on a stop is held for it, not
     * dropped as idle; call it where the start is asked for (the platform
     * channel's handler), before the start is queued behind other work. The
     * start that follows takes it; one that never comes hands it to
     * [abandonGeneration].
     */
    internal fun beginGeneration(): HeldCancel.Generation = heldCancel.started()

    /** Whether a generation counts as running for a stop; for tests. */
    internal fun generationRunning(): Boolean = heldCancel.anyRunning()

    /** A generation from [beginGeneration] that will never start. */
    internal fun abandonGeneration(generation: HeldCancel.Generation) =
        heldCancel.refused(generation)

    /** [generateResponse] for a generation [beginGeneration] began, or null. */
    internal fun generateResponse(generation: HeldCancel.Generation?): String {
        val text = StringBuilder()
        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        startAsync(
            begun = generation,
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        ) { result, _ ->
            if (result != null) text.append(result)
        }
        settled.await()
        refusal.get()?.let { throw it }
        return text.toString()
    }

    override fun generateResponseAsync(onSettled: () -> Unit) =
        generateResponseAsync(null, onSettled)

    /** [generateResponseAsync] for a generation [beginGeneration] began. */
    internal fun generateResponseAsync(
        generation: HeldCancel.Generation?,
        onSettled: () -> Unit,
    ) {
        // A refusal the previous turn left behind belongs to that turn: it is
        // not this turn's to report.
        pendingLegacyError.set(null)
        startAsync(generation, onSettled, onRefusal = { emitLegacyError(it) }) { result, done ->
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
    internal fun flushPendingError() {
        val error = pendingLegacyError.getAndSet(null) ?: return
        errorFlow.tryEmit(error)
    }

    /**
     * The same flush, once the legacy flow actually has a subscriber. The
     * subscription count is the fact a fixed delay was guessing at, and the
     * turn that follows a refusal can start before that delay is over.
     */
    suspend fun flushPendingErrorWhenCollected() {
        errorFlow.subscriptionCount.first { it > 0 }
        flushPendingError()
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
    ) = generateResponseAsyncTagged(null, onResult, onSettled, onRefusal)

    /** [generateResponseAsyncTagged] for a generation [beginGeneration] began. */
    internal fun generateResponseAsyncTagged(
        generation: HeldCancel.Generation?,
        onResult: (String, Boolean) -> Unit,
        onSettled: () -> Unit = {},
        onRefusal: (Throwable) -> Unit = {},
    ) {
        startAsync(generation, onSettled, onRefusal) { result, done ->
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
        begun: HeldCancel.Generation?,
        onSettled: () -> Unit,
        onRefusal: (Throwable) -> Unit,
        listener: ProgressListener<String>,
    ) {
        val wroteText = AtomicBoolean(false)
        val doneForwarded = AtomicBoolean(false)
        val doneArrived = CountDownLatch(1)
        val generation = begun ?: heldCancel.started()
        val recording = object : ProgressListener<String> {
            override fun run(result: String?, done: Boolean) {
                when {
                    done -> heldCancel.ended(generation)
                    !result.isNullOrEmpty() -> heldCancel.reported(generation)
                }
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
            // The snapshot a turn restores to is the one taken before its first
            // input, so the next turn has to take a fresh one. Marking it here,
            // under the lock the adds take, closes the window the worker left
            // open: a next-turn chunk that arrives before the worker settles
            // this turn would otherwise keep the old snapshot, and a refusal
            // would restore the turn before.
            // A close that came first (closeModel, cleanup, or the session
            // closed between the platform's lookup and this start) leaves a
            // native session that must not generate.
            synchronized(sessionLock) {
                check(!closed) { "The session is closed" }
                snapshotStale = true
                session
            }.generateResponseAsync(recording)
        } catch (t: Throwable) {
            // Anything thrown here skipped the future, so nothing else will end
            // the generation for the gate.
            heldCancel.refused(generation)
            gate.end()
            if (t is Exception && isOverflow(t) && restoreAfterRefusal()) {
                onSettled()
                onRefusal(overflow(t))
                return
            }
            onSettled()
            throw t
        }

        heldCancel.confirmed(generation)

        val failure = AtomicReference<Throwable?>(null)
        future.addListener({
            // MediaPipe's callback thread. Reading the future and ending the
            // gate are cheap and must not queue behind the worker: the probe
            // below can sit in awaitIdle for the full snapshot wait, and
            // another session's gate.end() behind it would report a healthy
            // turn minutes late.
            try {
                future.get()
            } catch (e: ExecutionException) {
                failure.set(e.cause ?: e)
            } catch (t: Throwable) {
                failure.set(t)
            }
            heldCancel.ended(generation)
            gate.end()
            try {
                gate.worker.execute {
                    try {
                        val failed = failure.get()
                        if (failed != null) {
                            // A future that fails without a done: nothing else will
                            // report it, so the turn ends here.
                            deliverError(failed, onRefusal, doneForwarded, listener)
                            return@execute
                        }
                        // 0.10.35 sets the future and only then reports done, so a
                        // decision taken here can miss it: every thread idle, the
                        // text streamed, and the turn never ends in Dart. Wait for
                        // both before deciding what the turn was.
                        doneArrived.await(DONE_WAIT_MS, TimeUnit.MILLISECONDS)
                        when (if (wroteText.get()) SessionState.ALIVE else probeSession()) {
                            // Dead after a refused input. With a snapshot the turn
                            // is a context limit and the session goes back to what
                            // it held; without one there is nothing to go back to
                            // and the caller has to rebuild.
                            SessionState.REFUSED ->
                                if (restoreAfterRefusal()) {
                                    onRefusal(overflow(null))
                                } else {
                                    deliverError(sessionGone(), onRefusal, doneForwarded, listener)
                                }
                            // Dead for a reason that is not the window: an error,
                            // never a context limit.
                            SessionState.FAILED ->
                                deliverError(sessionGone(), onRefusal, doneForwarded, listener)
                            // Could not be asked: the turn ended with no text and
                            // nothing says why, so it is not a success.
                            SessionState.UNKNOWN ->
                                deliverError(sessionUnknown(), onRefusal, doneForwarded, listener)
                            SessionState.ALIVE ->
                                if (!doneForwarded.getAndSet(true)) listener.run("", true)
                        }
                    } catch (e: Exception) {
                        Log.e(TAG, "Work after the turn failed", e)
                        deliverError(e, onRefusal, doneForwarded, listener)
                    } finally {
                        onSettled()
                    }
                }
            } catch (e: RejectedExecutionException) {
                // The engine is closing and its worker is gone: nothing can
                // finish the turn on it, so it ends here rather than never.
                Log.w(TAG, "The engine closed before the turn's work could run", e)
                deliverError(e, onRefusal, doneForwarded, listener)
                onSettled()
            }
        }, { it.run() })
    }

    /**
     * Ends a turn that has no text and no future: the error reaches the caller
     * once, through the same channel a refusal uses, so the tagged lane reports
     * an ERROR event and the legacy lane an error on its flow. The `done` that
     * was held back is not sent as an empty success on top of it.
     */
    private fun deliverError(
        error: Throwable,
        onRefusal: (Throwable) -> Unit,
        doneForwarded: AtomicBoolean,
        listener: ProgressListener<String>,
    ) {
        doneForwarded.set(true)
        try {
            onRefusal(error)
        } catch (t: Throwable) {
            // The delivery itself failed. Nothing else can report it, so log it
            // and let the turn end with no text rather than hang.
            Log.e(TAG, "Could not deliver the turn error", t)
            listener.run("", true)
        }
    }

    /**
     * Runs [block] on the session this turn's input goes to, with the snapshot
     * taken before the turn's first input. A clone that cannot be taken leaves
     * [snapshot] null, and a refusal then has nothing to restore: the turn
     * keeps its plain error and the session stays as it is.
     *
     * The snapshot has to wait for the engine to be idle (another session's
     * reply can take minutes), and that wait is outside [sessionLock]: under it,
     * the session's cancel, its token count and the worker's restore would
     * stall behind it. What stays under the lock is the check that the
     * snapshot is still stale, the clone and the add, in one piece, so a
     * restore or a next turn's mark that came in during the wait is seen and no
     * input is added to a session whose snapshot was not taken for it.
     */
    private fun <T> onTurnSession(block: (LlmInferenceSession) -> T): T {
        var attempt = 0
        while (true) {
            // A clone taken while another session generates fails and leaks, and
            // an input added without the snapshot has nothing to go back to, so
            // a wait that runs out fails the input: it reaches Dart as an error
            // of this call instead of a turn that runs unprotected.
            if (snapshotStale && !gate.awaitIdle(snapshotWaitMs)) {
                throw IllegalStateException(engineBusy())
            }
            synchronized(sessionLock) {
                check(!closed) { "The session is closed" }
                if (!snapshotStale) return block(session)
                // A clone taken while a generation started in between throws
                // BUSY_MARKER; the wait is repeated once, outside the lock.
                if (refreshSnapshot(mayRetry = attempt == 0)) return block(session)
            }
            attempt++
        }
    }

    /**
     * Starts the turn on a clone of the session as the last turn left it, and
     * keeps that session itself as the snapshot to go back to. Never waits:
     * the caller has waited for the engine to be idle, and a clone that still
     * meets a running generation says so at once. Returns false only for that
     * case when [mayRetry], leaving the snapshot stale. Holds [sessionLock].
     *
     * Why the turn does not run on the session itself: a turn whose decode
     * reaches the window ends normally ("Reached max sequence length. Decoding
     * aborted."), but the next `generateResponseAsync` on that session never
     * calls back, and the engine stays locked for every session ("Previous
     * invocation still processing"). Nothing tells a turn that ended that way
     * from one that did not, and a clone of such a session is clean (the next
     * turn is then refused as an overflow, as any turn that does not fit), so
     * every turn starts on a fresh clone. The session it leaves is only ever
     * cloned or closed, never generated on again.
     */
    private fun refreshSnapshot(mayRetry: Boolean): Boolean {
        val fresh = try {
            session.cloneSession()
        } catch (e: Exception) {
            if (e.message?.contains(BUSY_MARKER) == true) {
                if (mayRetry) {
                    Log.w(TAG, "The engine started generating again; retrying the snapshot", e)
                    return false
                }
                throw IllegalStateException(engineBusy(), e)
            }
            // The session the last turn left no longer clones: it is dead. The
            // snapshot is what it held before that turn, and still good.
            return replaceDeadSession(e)
        }
        retireSnapshot()
        snapshot = session
        session = fresh
        snapshotStale = false
        return true
    }

    /**
     * The live session cannot be cloned, so a turn that failed before it could
     * be restored left it dead. The turn starts on a clone of the snapshot
     * instead, and the dead session is closed. With no snapshot, or one that
     * does not clone either, there is nothing to run on: the input fails with
     * an error, and no turn ever runs on a session that cannot be put back.
     */
    private fun replaceDeadSession(cause: Exception): Boolean {
        Log.w(TAG, "Could not clone the session before the turn", cause)
        val good = snapshot ?: throw IllegalStateException(sessionGone().message, cause)
        val fresh = try {
            good.cloneSession()
        } catch (e: Exception) {
            if (e.message?.contains(BUSY_MARKER) == true) {
                throw IllegalStateException(engineBusy(), e)
            }
            throw IllegalStateException(sessionGone().message, e)
        }
        retire(session)
        session = fresh
        snapshotStale = false
        return true
    }

    /** Moves the snapshot of the turn before to the engine's close list. */
    private fun retireSnapshot() {
        val old = snapshot ?: return
        snapshot = null
        retire(old)
    }

    /** Closes [old] now if the engine allows it, else hands it to the engine's
     *  list of sessions to close at its next idle point (see
     *  [SessionGate.release]): it is never dropped. */
    private fun retire(old: LlmInferenceSession) {
        gate.release(old)
        gate.closeOrphans()
    }

    private fun engineBusy(what: String = "the input was not added"): String =
        "Another session of this engine was still generating after " +
            "${"%.1f".format(java.util.Locale.ROOT, snapshotWaitMs / 1000.0)} s; $what"

    /** What a clone taken after a turn that wrote no text says. */
    private enum class SessionState { ALIVE, REFUSED, FAILED, UNKNOWN }

    /**
     * Whether the session can still take input: a clone is the cheapest call
     * that answers it, and it is the one a dead session throws on.
     *
     * A clone that fails because another session is generating says nothing
     * about this one, so the answer waits for the engine to be idle first. A
     * dead session is either the refusal this class expects (`OUT_OF_RANGE`,
     * "Input is too long") or the graph's own failure ("Graph has errors",
     * which is what #882 reported), and those are not the same thing to the
     * caller: the first is a context limit, the second is an error.
     */
    private fun probeSession(): SessionState {
        if (!gate.awaitIdle(snapshotWaitMs)) {
            Log.w(TAG, "Could not tell whether the session is alive: the engine is busy")
            return SessionState.UNKNOWN
        }
        val probe = try {
            synchronized(sessionLock) { session.cloneSession() }
        } catch (e: Exception) {
            return when {
                e.message?.contains(BUSY_MARKER) == true -> {
                    Log.w(TAG, "The engine is still generating; could not tell", e)
                    SessionState.UNKNOWN
                }
                isOverflow(e) -> SessionState.REFUSED
                else -> {
                    Log.w(TAG, "The session no longer takes a clone", e)
                    SessionState.FAILED
                }
            }
        }
        // The probe is a healthy clone; failing to close it says nothing about
        // the session, and it must not be taken for a dead one.
        gate.release(probe)
        return SessionState.ALIVE
    }

    /** The turn wrote no text and the session could not be asked whether it is
     *  alive: an error, never a success with nothing in it. */
    private fun sessionUnknown(): Exception = IllegalStateException(
        "A turn that produced no text could not be checked: " + engineBusy().substringBefore(";"),
    )

    /** The session is unusable and there is no snapshot to put back, so the
     *  caller has to rebuild it: an error, not a context limit. */
    private fun sessionGone(): Exception = IllegalStateException(
        "The session is no longer usable after a turn that produced no text",
    )

    /** Puts the session back to the snapshot taken before the refused turn and
     *  closes the dead one. Returns whether there was a snapshot to go back
     *  to. Runs on the worker: a close on MediaPipe's callback thread can
     *  delete the session under the call that reported the refusal. */
    private fun restoreAfterRefusal(): Boolean = synchronized(sessionLock) {
        val restore = snapshot ?: return@synchronized false
        // Another session may be generating by now, and a close fails then.
        retire(session)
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

    /**
     * MediaPipe refuses a count while any session of the engine generates
     * ("Previous invocation still processing"), so the count waits for the
     * engine to be idle, outside [sessionLock] as an input does. A generation
     * that starts between the wait and the count makes it wait again. The
     * count after a reply can arrive before its own turn's future: it waits
     * for that turn's end, which MediaPipe's callback thread reports.
     */
    override fun sizeInTokens(prompt: String): Int {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(snapshotWaitMs)
        var warned = false
        while (true) {
            val left = TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime())
            // A close wakes the wait (see [close]).
            val idle = left > 0 && gate.awaitIdle(left) { closed }
            check(!closed) { "The session is closed" }
            if (!idle) throw IllegalStateException(engineBusy("the tokens were not counted"))
            try {
                return synchronized(sessionLock) {
                    check(!closed) { "The session is closed" }
                    session.sizeInTokens(prompt)
                }
            } catch (e: IllegalStateException) {
                if (e.message?.contains(BUSY_MARKER) != true) throw e
                if (!warned) {
                    warned = true
                    Log.w(TAG, "The engine started generating again; the count waits for it", e)
                }
                Thread.sleep(BUSY_RETRY_MS)
            }
        }
    }

    override fun cancelGeneration() = heldCancel.request()

    private fun cancelNow() {
        try {
            synchronized(sessionLock) { session }.cancelGenerateResponseAsync()
        } catch (e: Exception) {
            Log.w(TAG, "cancelGeneration failed", e)
        }
    }

    override fun close() {
        synchronized(sessionLock) {
            if (closed) return
            closed = true
            // Every session this one held ends here, once: closed now, or
            // handed to the engine when a generation is running.
            val all = listOfNotNull(snapshot) + session
            snapshot = null
            all.forEach { gate.release(it) }
        }
        // A count waiting for the engine fails now, not when it is idle.
        gate.wake()
    }
}
