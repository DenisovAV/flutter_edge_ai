package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import android.content.Context
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.stubbing.Answer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * MediaPipe can refuse a close as busy for a moment after the last generation
 * ended (its callback still holds the invocation lock). An orphan close is
 * retried then, with a growing delay and a bounded number of times.
 */
class SessionGateRetryTest {

    /** A session whose first [busyCloses] closes fail as busy. */
    private class Orphan(val busyCloses: Int, val onClose: (Int) -> Unit = {}) {
        val closes = AtomicInteger()
        val closed = AtomicInteger()
        val mock: LlmInferenceSession = mock(LlmInferenceSession::class.java, Answer { inv ->
            if (inv.method.name == "close") {
                val n = closes.incrementAndGet()
                onClose(n)
                if (n <= busyCloses) {
                    throw IllegalStateException(
                        "Previous invocation still processing. Wait for done=true.",
                    )
                }
                closed.incrementAndGet()
            }
            null
        })
    }

    private fun orphaned(gate: SessionGate, o: Orphan) {
        gate.begin()
        gate.release(o.mock)
        assertEquals("closed while a generation ran", 0, o.closes.get())
        gate.end()
    }

    private fun waitFor(timeoutMs: Long, done: () -> Boolean) {
        val end = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        while (!done() && System.nanoTime() < end) Thread.sleep(5)
    }

    @Test(timeout = 30_000)
    fun aCloseRefusedAsBusyRightAfterTheLastEndIsRetriedAndCloses() {
        val gate = SessionGate()
        val o = Orphan(busyCloses = 3)
        orphaned(gate, o)
        waitFor(10_000) { o.closed.get() == 1 }
        assertEquals("never closed", 1, o.closed.get())
        assertEquals(4, o.closes.get())
    }

    @Test(timeout = 30_000)
    fun theRetriesAreBoundedAndDelayed() {
        val gate = SessionGate()
        val o = Orphan(busyCloses = Int.MAX_VALUE)
        val start = System.nanoTime()
        orphaned(gate, o)
        val all = 1 + SessionGate.MAX_RETRIES
        waitFor(10_000) { o.closes.get() >= all }
        val tookMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start)
        assertEquals(all, o.closes.get())
        val delays = (0 until SessionGate.MAX_RETRIES).sumOf { SessionGate.retryDelayMs(it) }
        assertTrue("retried without its delays: $tookMs ms", tookMs >= delays)
        Thread.sleep(1_500)
        assertEquals("kept retrying after the last", all, o.closes.get())
        // The next idle point tries again.
        gate.begin()
        gate.end()
        waitFor(5_000) { o.closes.get() > all }
        assertTrue("the next end() did not try again", o.closes.get() > all)
    }

    // MediaPipe frees an engine only with its last session, so one left open
    // when the engine closes keeps the whole model in memory.
    @Test(timeout = 30_000)
    fun aSessionStillOpenAtShutdownIsClosedAfterIt() {
        val gate = SessionGate()
        // Refused as busy with no generation counted: no end() will come.
        val o = Orphan(busyCloses = 1)
        gate.release(o.mock)
        assertEquals(1, o.closes.get())
        gate.shutdown()
        waitFor(10_000) { o.closed.get() == 1 }
        assertEquals("left open, so the engine is never freed", 1, o.closed.get())
    }

    @Test(timeout = 30_000)
    fun aRetryPendingAtShutdownStillCloses() {
        val gate = SessionGate()
        val o = Orphan(busyCloses = 4)
        orphaned(gate, o)
        waitFor(10_000) { o.closes.get() >= 2 }
        gate.shutdown()
        waitFor(10_000) { o.closed.get() == 1 }
        assertEquals("left open, so the engine is never freed", 1, o.closed.get())
    }

    /** Shuts [gate] down while the close number [during] of [busyCloses] busy
     *  ones is running, so the pass holds the session. */
    private fun shutDownDuring(gate: SessionGate, during: Int, busyCloses: Int): Orphan {
        val inClose = CountDownLatch(1)
        val shutDown = CountDownLatch(1)
        val o = Orphan(busyCloses) { n ->
            if (n == during) {
                inClose.countDown()
                shutDown.await(10, TimeUnit.SECONDS)
            }
        }
        orphaned(gate, o)
        assertTrue(inClose.await(15, TimeUnit.SECONDS))
        gate.shutdown()
        shutDown.countDown()
        return o
    }

    @Test(timeout = 30_000)
    fun aShutdownDuringTheLastRetryStillClosesItsSessions() {
        val last = 1 + SessionGate.MAX_RETRIES
        val o = shutDownDuring(SessionGate(), during = last, busyCloses = last)
        waitFor(10_000) { o.closed.get() == 1 }
        assertEquals("the last retry's session was forgotten", 1, o.closed.get())
    }

    // Close 8 is retry 7, with one retry left: five more busy closes need the
    // retries to start again.
    @Test(timeout = 30_000)
    fun aShutdownDuringRetrySevenStartsTheRetriesAgain() {
        val o = shutDownDuring(SessionGate(), during = 8, busyCloses = 13)
        waitFor(10_000) { o.closed.get() == 1 }
        assertEquals("only what was left of the old retries ran", 1, o.closed.get())
        assertEquals(14, o.closes.get())
    }

    @Test(timeout = 30_000)
    fun theFreshRetriesStopWhenTheSessionStaysBusy() {
        val last = 1 + SessionGate.MAX_RETRIES
        val o = shutDownDuring(SessionGate(), during = last, busyCloses = Int.MAX_VALUE)
        waitFor(10_000) { o.closes.get() >= 2 * last }
        Thread.sleep(1_500)
        assertEquals("one fresh round, then no more", 2 * last, o.closes.get())
    }

    @Test(timeout = 30_000)
    fun theRetriesAfterShutdownAreBounded() {
        val gate = SessionGate()
        val o = Orphan(busyCloses = Int.MAX_VALUE)
        gate.release(o.mock)
        gate.shutdown()
        val all = 1 + 1 + SessionGate.MAX_RETRIES
        waitFor(10_000) { o.closes.get() >= all }
        Thread.sleep(1_500)
        assertEquals(all, o.closes.get())
    }

    @Test(timeout = 30_000)
    fun aClosedEngineWaitsForItsLastSession() {
        val gate = SessionGate()
        val o = Orphan(busyCloses = 4)
        gate.release(o.mock)
        val engine = MediaPipeEngine(mock(Context::class.java), gate)
        engine.close()
        engine.awaitClosed()
        assertEquals(1, o.closed.get())
    }

    // The pass holds the session then, and the queue is empty.
    @Test(timeout = 30_000)
    fun theWaitCountsASessionThatIsBeingClosed() {
        val gate = SessionGate()
        val inClose = CountDownLatch(1)
        val go = CountDownLatch(1)
        val o = Orphan(busyCloses = 0) { inClose.countDown(); go.await() }
        orphaned(gate, o)
        inClose.await()
        assertEquals(false, gate.awaitOrphans(50))
        go.countDown()
        assertEquals(true, gate.awaitOrphans())
        assertEquals(1, o.closed.get())
    }

    @Test(timeout = 30_000)
    fun anEngineWhoseSessionStaysBusySaysSo() {
        val gate = SessionGate()
        gate.release(Orphan(busyCloses = Int.MAX_VALUE).mock)
        val engine = MediaPipeEngine(mock(Context::class.java), gate)
        engine.close()
        assertEquals(true, runCatching { engine.awaitClosed() }.isFailure)
    }

    @Test(timeout = 30_000)
    fun retryDelaysGrowFromTenMillisecondsToOneSecond() {
        assertEquals(10L, SessionGate.retryDelayMs(0))
        assertEquals(20L, SessionGate.retryDelayMs(1))
        assertEquals(640L, SessionGate.retryDelayMs(6))
        assertEquals(1_000L, SessionGate.retryDelayMs(7))
        assertEquals(1_000L, SessionGate.retryDelayMs(40))
    }
}
