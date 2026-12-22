package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import java.util.concurrent.Executor
import java.util.concurrent.Executors

/**
 * When a session's cancel reaches MediaPipe. MediaPipe 0.10.35 aborts the
 * process (`llm_litert_executor.cc` "Check failed:
 * !rolled_back_token_id.empty()", at the next decode on the engine) when a
 * cancel reaches a generation within milliseconds of its start. So a cancel
 * asked for while a generation runs but has reported no text yet is held, and
 * sent when its first text arrives; a generation that ends first needs none.
 * A prefill cannot be interrupted anyway, so the stop still takes effect at
 * the first decode step. A cancel after the first text is sent at once. A
 * cancel with no generation running is dropped ([dropped]): it stops nothing,
 * and MediaPipe would discard the input already added for the next turn.
 *
 * Each generation keeps its own state ([Generation]): a held cancel is sent
 * only while the generation it was held for still runs, and a start MediaPipe
 * refuses gives the previous generation back. [cancel] is never called under
 * this object's lock, which MediaPipe's callback thread takes.
 *
 * [runLater] sends a held cancel off MediaPipe's callback thread, the one
 * reporting the text.
 */
internal class HeldCancel(
    private val cancel: () -> Unit,
    private val runLater: Executor = CANCEL_THREAD,
    private val dropped: () -> Unit = {},
) {
    /** One generation. Its fields are read and written under the lock. */
    inner class Generation internal constructor(internal var previous: Generation?) {
        internal var running = true
        internal var reported = false
        internal var held = false
    }

    private var current: Generation? = null

    /** A generation is about to start; it is the one a cancel applies to. */
    fun started(): Generation = synchronized(this) { Generation(current).also { current = it } }

    /** MediaPipe took [g]: nothing will give the previous one back. */
    fun confirmed(g: Generation) = synchronized(this) { g.previous = null }

    /** MediaPipe refused [g]: the generation before it is current again, its
     *  held cancel kept. A cancel held for [g] was meant for what runs, so it
     *  passes to that generation: held while it has reported nothing, sent now
     *  once it has. */
    fun refused(g: Generation) {
        val send = synchronized(this) {
            val wasHeld = g.held
            g.running = false
            g.held = false
            val back = g.previous
            if (current === g) {
                current = back
            } else {
                // A later generation began meanwhile: it now follows the one
                // before [g].
                var n = current
                while (n != null && n.previous !== g) n = n.previous
                n?.previous = back
            }
            g.previous = null
            when {
                !wasHeld || back == null || !back.running -> false
                !back.reported -> {
                    back.held = true
                    false
                }
                else -> true
            }
        }
        if (send) cancel()
    }

    /** The session's cancel: sent now, held until the first text, or dropped
     *  when no generation runs. */
    fun request() {
        val now = synchronized(this) {
            val g = current
            when {
                g == null || !g.running -> null
                !g.reported -> {
                    g.held = true
                    false
                }
                else -> true
            }
        }
        when (now) {
            null -> dropped()
            true -> cancel()
            false -> {}
        }
    }

    /** [g] reported text: its held cancel goes now. A generation reporting
     *  text is the one MediaPipe runs, even when a later one has begun and not
     *  started yet; only its end stops the send. */
    fun reported(g: Generation) {
        val send = synchronized(this) {
            if (!g.running) return
            val send = g.held
            g.reported = true
            g.held = false
            send
        }
        if (!send) return
        runLater.execute {
            val still = synchronized(this) { g.running }
            if (still) cancel()
        }
    }

    /** Whether a generation is running now; for tests. */
    internal fun anyRunning(): Boolean = synchronized(this) { current?.running == true }

    /** [g] ended: its held cancel is dropped. */
    fun ended(g: Generation) = synchronized(this) {
        g.running = false
        g.held = false
    }

    private companion object {
        val CANCEL_THREAD: Executor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "mediapipe-held-cancel").apply { isDaemon = true }
        }
    }
}
