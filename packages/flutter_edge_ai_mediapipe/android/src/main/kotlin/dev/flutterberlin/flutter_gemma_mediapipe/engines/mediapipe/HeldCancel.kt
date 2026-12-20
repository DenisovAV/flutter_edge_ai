package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import java.util.concurrent.Executor
import java.util.concurrent.Executors

/**
 * When a session's cancel reaches MediaPipe. MediaPipe 0.10.35 aborts the
 * process (`llm_litert_executor.cc` "Check failed:
 * !rolled_back_token_id.empty()", at the next decode on the engine) when a
 * cancel reaches a generation within milliseconds of its start. So a cancel
 * asked for while a generation runs but has reported nothing yet is held, and
 * sent when the first partial result arrives; a generation that ends first
 * needs none. A prefill cannot be interrupted anyway, so the stop still takes
 * effect at the first decode step. A cancel after the first partial result,
 * or with no generation running, is sent at once.
 *
 * [runLater] sends a held cancel: off MediaPipe's callback thread, which is
 * the one reporting the partial result.
 */
internal class HeldCancel(
    private val cancel: () -> Unit,
    private val runLater: Executor = CANCEL_THREAD,
) {
    private var running = false
    private var reported = false
    private var held = false

    /** A generation is about to start. */
    fun started() = synchronized(this) {
        running = true
        reported = false
        held = false
    }

    /** The session's cancel: sent now, or held until the first partial result. */
    fun request() {
        val now = synchronized(this) {
            if (running && !reported) {
                held = true
                false
            } else {
                true
            }
        }
        if (now) cancel()
    }

    /** A partial result arrived: a held cancel goes now. */
    fun reported() {
        val send = synchronized(this) {
            val send = running && held
            reported = true
            held = false
            send
        }
        if (send) runLater.execute { cancel() }
    }

    /** The generation ended: a held cancel is dropped. */
    fun ended() = synchronized(this) {
        running = false
        held = false
    }

    private companion object {
        val CANCEL_THREAD: Executor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "mediapipe-held-cancel").apply { isDaemon = true }
        }
    }
}
