package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import org.junit.Assert.assertEquals
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.stubbing.Answer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executor

/**
 * MediaPipe 0.10.35 aborts the process when a cancel reaches a generation
 * within milliseconds of its start ("Check failed:
 * !rolled_back_token_id.empty()"), so a cancel before the first partial
 * result is held until that result, and dropped when the generation ends
 * first.
 */
class MediaPipeSessionHeldCancelTest {

    /** A MediaPipe session that logs its calls; a clone shares the log. */
    private class Fake(val calls: CopyOnWriteArrayList<String> = CopyOnWriteArrayList()) {
        var listener: ProgressListener<String>? = null
        /** What the next start throws: MediaPipe refusing an overlapping one. */
        var generateThrows: Throwable? = null
        val future: SettableFuture<String> = SettableFuture.create()
        val clones = CopyOnWriteArrayList<Fake>()
        val mock: LlmInferenceSession = mock(LlmInferenceSession::class.java, Answer { inv ->
            when (inv.method.name) {
                "generateResponseAsync" -> {
                    generateThrows?.let { generateThrows = null; throw it }
                    @Suppress("UNCHECKED_CAST")
                    listener = inv.arguments[0] as ProgressListener<String>
                    calls.add("generate"); future
                }
                "cancelGenerateResponseAsync" -> { calls.add("cancel"); null }
                "cloneSession" -> Fake(calls).also { clones.add(it) }.mock
                "sizeInTokens" -> 1
                else -> null
            }
        })
    }

    private val inline = Executor { it.run() }

    private fun start(): Pair<MediaPipeSession, Fake> {
        val root = Fake()
        val s = MediaPipeSession(
            SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
            root.mock, SessionGate(), 120_000L, inline,
        )
        s.addQueryChunk("q")
        s.generateResponseAsyncTagged({ _, _ -> }, {}, {})
        val on = (listOf(root) + root.clones).first { it.listener != null }
        return s to on
    }

    private fun Fake.cancels() = calls.count { it == "cancel" }

    @Test(timeout = 30_000)
    fun aCancelBeforeTheFirstPartialResultIsSentWithIt() {
        val (s, on) = start()
        s.cancelGeneration()
        assertEquals("sent before the first partial result", 0, on.cancels())
        on.listener!!.run("Hel", false)
        assertEquals(1, on.cancels())
        on.listener!!.run("lo", false)
        assertEquals("sent twice", 1, on.cancels())
    }

    @Test(timeout = 30_000)
    fun aCancelHeldWhenTheGenerationEndsIsNeverSent() {
        val (s, on) = start()
        s.cancelGeneration()
        on.future.set("r")
        on.listener!!.run(null, true)
        assertEquals(0, on.cancels())
        // The next generation starts with nothing held.
        on.listener!!.run("x", false)
        assertEquals(0, on.cancels())
    }

    @Test(timeout = 30_000)
    fun aCancelAfterTheFirstPartialResultGoesAtOnce() {
        val (s, on) = start()
        on.listener!!.run("Hel", false)
        s.cancelGeneration()
        assertEquals(1, on.cancels())
    }

    @Test(timeout = 30_000)
    fun anEmptyPartialResultDoesNotReleaseAHeldCancel() {
        val (s, on) = start()
        s.cancelGeneration()
        on.listener!!.run("", false)
        on.listener!!.run(null, false)
        assertEquals(0, on.cancels())
        on.listener!!.run("Hel", false)
        assertEquals(1, on.cancels())
    }

    @Test(timeout = 30_000)
    fun aRefusedOverlappingStartKeepsTheRunningGenerationsHeldCancel() {
        val (s, on) = start()
        s.cancelGeneration()
        on.generateThrows = IllegalStateException(
            "Previous invocation still processing. Wait for done=true.",
        )
        try {
            s.generateResponseAsyncTagged({ _, _ -> }, {}, {})
        } catch (_: IllegalStateException) {
        }
        on.listener!!.run("Hel", false)
        assertEquals("the first generation's held cancel was lost", 1, on.cancels())
    }

    @Test(timeout = 30_000)
    fun aHeldCancelQueuedForAGenerationThatEndsIsNotSentToTheNextOne() {
        val queued = CopyOnWriteArrayList<Runnable>()
        var cancels = 0
        val held = HeldCancel({ cancels++ }, Executor { queued.add(it) })
        val first = held.started()
        held.confirmed(first)
        held.request()
        held.reported(first)
        assertEquals(1, queued.size)
        held.ended(first)
        val second = held.started()
        held.confirmed(second)
        queued.forEach { it.run() }
        assertEquals("a cancel meant for the first generation stopped the next", 0, cancels)
    }

    // MediaPipe's cancel on an idle session discards the input already added
    // for the next turn, and stops nothing.
    @Test(timeout = 30_000)
    fun aCancelWithNoGenerationRunningIsNotSent() {
        val root = Fake()
        val s = MediaPipeSession(
            SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
            root.mock, SessionGate(), 120_000L, inline,
        )
        s.cancelGeneration()
        assertEquals(0, root.cancels())
    }

    @Test(timeout = 30_000)
    fun aCancelAfterTheGenerationEndedIsNotSent() {
        val (s, on) = start()
        on.listener!!.run("Hel", false)
        on.future.set("r")
        on.listener!!.run("lo", true)
        s.cancelGeneration()
        assertEquals(0, on.cancels())
    }

    @Test(timeout = 30_000)
    fun aCancelBetweenTheStartAndMediaPipesPredictIsHeldNotDropped() {
        var cancels = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() })
        val g = held.started()
        held.request()
        held.confirmed(g)
        held.reported(g)
        assertEquals(1, cancels)
    }
}
