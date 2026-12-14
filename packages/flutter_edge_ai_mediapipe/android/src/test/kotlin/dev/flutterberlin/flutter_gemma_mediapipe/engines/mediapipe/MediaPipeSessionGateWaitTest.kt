package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.invocation.InvocationOnMock
import org.mockito.stubbing.Answer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

/**
 * The two leftovers of #1000, on a JVM fake (follow-up to #1000, part of #882).
 *
 * 1. The wait for another session's generation (a snapshot clone must not run
 *    while the engine generates) must not happen inside the session lock:
 *    the session's cancel, its token count and the worker's restore would
 *    stall behind a wait of up to two minutes.
 * 2. A turn whose decode reaches the window ends normally ("Reached max
 *    sequence length. Decoding aborted."), but the next `generateResponseAsync`
 *    on that session never calls back and keeps the engine locked, so the
 *    gate counts a generation that never ends and every later input of every
 *    session waits on it. A clone of such a session is clean (measured on an
 *    arm64 emulator, Qwen2.5-0.5B at maxTokens 512), so a turn has to run on
 *    a clone, never on the session the last turn left.
 */
class MediaPipeSessionGateWaitTest {

    /**
     * A MediaPipe session. [wedged] is the state a decode that hit the window
     * leaves: its next generation never reports anything. A clone is a new,
     * healthy one; every call of every clone is logged in [calls].
     */
    private class Fake(val calls: CopyOnWriteArrayList<String> = CopyOnWriteArrayList()) {
        var wedged = false
        var nextFuture: SettableFuture<String> = SettableFuture.create()
        var listener: ProgressListener<String>? = null
        var generateThrows: Throwable? = null
        val clones = CopyOnWriteArrayList<Fake>()
        val mock: LlmInferenceSession =
            mock(LlmInferenceSession::class.java, Answer { inv: InvocationOnMock ->
                when (inv.method.name) {
                    "generateResponseAsync" -> {
                        @Suppress("UNCHECKED_CAST")
                        listener = inv.arguments[0] as ProgressListener<String>
                        calls.add("generate")
                        generateThrows?.let { throw it }
                        if (wedged) SettableFuture.create<String>() else nextFuture
                    }
                    "addQueryChunk" -> { calls.add("chunk:${inv.arguments[0]}"); null }
                    "cancelGenerateResponseAsync" -> { calls.add("cancel"); null }
                    "sizeInTokens" -> { calls.add("size"); 7 }
                    "cloneSession" -> {
                        calls.add("clone")
                        Fake(calls).also { clones.add(it) }.mock
                    }
                    else -> null
                }
            })
    }

    private fun session(f: Fake, gate: SessionGate) = MediaPipeSession(
        SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(), f.mock, gate,
    )

    // Leftover 1. B's first input waits for A's generation to end before it
    // clones. While it waits, B's own cancel and token count must not block.
    @Test(timeout = 60_000)
    fun theSnapshotWaitDoesNotHoldTheSessionLock() {
        val gate = SessionGate()
        val a = Fake()
        val b = Fake()
        val sa = session(a, gate)
        val sb = session(b, gate)

        sa.addQueryChunk("A prompt")
        sa.generateResponseAsyncTagged({ _, _ -> }, {}, {})   // A is generating; its future is open

        val added = CountDownLatch(1)
        val addFailure = AtomicReference<Throwable?>(null)
        thread(name = "b-add") {
            try { sb.addQueryChunk("B prompt") } catch (t: Throwable) { addFailure.set(t) }
            added.countDown()
        }
        // B's add is now parked on the engine, not on a lock.
        Thread.sleep(500)
        assertEquals("B must not clone while A generates", 0, b.calls.count { it == "clone" })

        val others = CountDownLatch(2)
        thread(name = "b-cancel") { sb.cancelGeneration(); others.countDown() }
        thread(name = "b-size") { sb.sizeInTokens("x"); others.countDown() }
        assertTrue(
            "cancel and sizeInTokens of B blocked behind its snapshot wait (session lock held)",
            others.await(5, TimeUnit.SECONDS),
        )

        // A ends: B's add goes through, after a clone taken on the idle engine.
        val aTurn = (listOf(a) + a.clones).first { it.listener != null }
        aTurn.listener!!.run("done", true)
        aTurn.nextFuture.set("done")
        assertTrue("B's add never finished", added.await(10, TimeUnit.SECONDS))
        assertEquals(null, addFailure.get())
        assertEquals(1, b.calls.count { it == "clone" })
        assertTrue(b.calls.indexOf("clone") < b.calls.indexOf("chunk:B prompt"))
    }

    // Leftover 2. Turn 1 ends the way a decode into the window ends: text, then
    // a done, then the session is wedged. Turn 2 must still end (here as the
    // overflow it is, which is how MediaPipe answers an input that does not fit
    // a full window) and leave the gate idle.
    @Test(timeout = 60_000)
    fun aTurnAfterAWindowFullTurnEndsAndLeavesTheGateIdle() {
        val gate = SessionGate()
        val f = Fake()
        val s = session(f, gate)

        s.addQueryChunk("count to sixty")
        val firstSettled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ _, _ -> }, { firstSettled.countDown() }, {})
        // The session the turn ran on: a clone of [f] once turns run on clones.
        val turn1 = (listOf(f) + f.clones).first { it.listener != null }
        turn1.listener!!.run("1 2 3", false)
        turn1.listener!!.run("4 5", true)      // decode reached the window; MediaPipe says done
        turn1.nextFuture.set("1 2 3 4 5")
        assertTrue(firstSettled.await(10, TimeUnit.SECONDS))
        turn1.wedged = true                     // ... and the session is left wedged

        // The window is full, so this input is refused by the graph.
        val refusal = AtomicReference<Throwable?>(null)
        val secondSettled = CountDownLatch(1)
        s.addQueryChunk("count again")
        val turn2 = turn1.clones.last()
        turn2.generateThrows = IllegalStateException(
            "Failed to predict async: %sOUT_OF_RANGE: Graph has errors: Input is too long " +
                "for the model to process: current_step(512) + input_size(38) was not less than maxTokens(512)",
        )
        s.generateResponseAsyncTagged({ _, _ -> }, { secondSettled.countDown() }, { refusal.set(it) })

        assertTrue(
            "the turn after a window-full turn never ended: it ran on the wedged session",
            secondSettled.await(5, TimeUnit.SECONDS),
        )
        assertTrue("expected the overflow, got ${refusal.get()}", refusal.get() is ContextOverflowException)
        assertTrue("the gate still counts a generation that never ended", gate.awaitIdle(1_000))
    }
}
