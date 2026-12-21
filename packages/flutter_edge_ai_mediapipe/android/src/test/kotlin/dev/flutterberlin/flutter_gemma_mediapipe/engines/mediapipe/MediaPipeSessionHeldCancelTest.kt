package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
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

    private fun idleSession(): Pair<MediaPipeSession, Fake> {
        val root = Fake()
        val s = MediaPipeSession(
            SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
            root.mock, SessionGate(), 120_000L, inline,
        )
        s.addQueryChunk("q")
        return s to root
    }

    private fun Fake.generating() = (listOf(this) + clones).first { it.listener != null }

    // The platform channel begins the generation in its handler and queues the
    // start; Dart's stop right after the start can run before the queued start.
    @Test(timeout = 30_000)
    fun aStopRightAfterAnAsyncStartIsHeldForItNotDropped() {
        val (s, root) = idleSession()
        val g = s.beginGeneration()
        s.cancelGeneration()
        s.generateResponseAsyncTagged(g, { _, _ -> }, {}, {})
        val on = root.generating()
        assertEquals("sent before the first partial result", 0, on.cancels())
        on.listener!!.run("Hel", false)
        assertEquals("the stop was dropped as idle", 1, on.cancels())
    }

    @Test(timeout = 30_000)
    fun aStopRightAfterABlockingStartIsHeldForItNotDropped() {
        val (s, root) = idleSession()
        val g = s.beginGeneration()
        s.cancelGeneration()
        val reply = java.util.concurrent.atomic.AtomicReference<String>()
        val t = Thread { reply.set(s.generateResponse(g)) }.apply { start() }
        val end = System.nanoTime() + 10_000_000_000L
        while ((listOf(root) + root.clones).none { it.listener != null } && System.nanoTime() < end) {
            Thread.sleep(5)
        }
        val on = root.generating()
        on.listener!!.run("Hel", false)
        assertEquals("the stop was dropped as idle", 1, on.cancels())
        on.future.set("Hel")
        on.listener!!.run("", true)
        t.join(10_000)
        assertEquals("Hel", reply.get())
    }

    @Test(timeout = 30_000)
    fun aBegunGenerationThatNeverStartsLeavesNothingHeld() {
        var cancels = 0
        var dropped = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() }, { dropped++ })
        val g = held.started()
        held.request()
        assertEquals("a stop for a begun generation was dropped", 0, dropped)
        held.refused(g)
        held.request()
        assertEquals("a stop after the abandoned start was held, not dropped", 1, dropped)
        held.reported(g)
        assertEquals(0, cancels)
    }

    // A stop held for a start MediaPipe then refuses was meant for what runs.
    @Test(timeout = 30_000)
    fun aStopHeldForARefusedStartPassesToTheRunningGeneration() {
        var cancels = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() })
        val first = held.started()
        held.confirmed(first)
        val second = held.started()
        held.request()
        held.refused(second)
        assertEquals("sent before the running generation reported text", 0, cancels)
        held.reported(first)
        assertEquals("the hold was lost with the refused start", 1, cancels)
    }

    @Test(timeout = 30_000)
    fun aStopHeldForARefusedStartIsSentToAGenerationThatAlreadyReported() {
        var cancels = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() })
        val first = held.started()
        held.confirmed(first)
        held.reported(first)
        val second = held.started()
        held.request()
        assertEquals(0, cancels)
        held.refused(second)
        assertEquals(1, cancels)
    }

    // A generation that reports text is the one MediaPipe runs, even when a
    // later start has begun and not been refused yet.
    @Test(timeout = 30_000)
    fun aHeldStopGoesToTheRunningGenerationWhileALaterStartIsPending() {
        var cancels = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() })
        val first = held.started()
        held.confirmed(first)
        held.request()
        val second = held.started()
        held.reported(first)
        held.refused(second)
        assertEquals("the stop was lost to the pending start", 1, cancels)
    }

    // Two starts refused in the order they began: the stop held for the
    // second goes to the running first, though a third began after it.
    @Test(timeout = 30_000)
    fun aRefusedStartThatIsNoLongerCurrentStillPassesItsHoldOn() {
        var cancels = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() })
        val first = held.started()
        held.confirmed(first)
        val second = held.started()
        held.request()
        val third = held.started()
        held.refused(second)
        held.refused(third)
        assertEquals("sent before the running generation reported text", 0, cancels)
        held.reported(first)
        assertEquals("the hold was lost with the refused start", 1, cancels)
    }

    @Test(timeout = 30_000)
    fun afterTwoRefusedStartsAStopReachesTheRunningGeneration() {
        var cancels = 0
        var dropped = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() }, { dropped++ })
        val first = held.started()
        held.confirmed(first)
        val second = held.started()
        val third = held.started()
        held.refused(second)
        held.refused(third)
        held.request()
        assertEquals("the running generation is no longer current", 0, dropped)
        held.reported(first)
        assertEquals("the stop did not reach the running generation", 1, cancels)
    }

    // closeModel, cleanup or a close between the platform's lookup and the
    // start: a closed native session must not generate.
    @Test(timeout = 30_000)
    fun aClosedSessionDoesNotStart() {
        val (s, root) = idleSession()
        val g = s.beginGeneration()
        s.close()
        var refused = false
        try {
            s.generateResponseAsyncTagged(g, { _, _ -> }, {}, {})
        } catch (_: IllegalStateException) {
            refused = true
        }
        assertTrue("a closed session started", refused)
        assertEquals("generated on a closed session", 0, root.calls.count { it == "generate" })
        assertFalse("its generation stays begun", s.generationRunning())
    }
}
