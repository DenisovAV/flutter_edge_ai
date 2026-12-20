package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.invocation.InvocationOnMock
import org.mockito.stubbing.Answer
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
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
 *    a clone, never on the session the last turn left. The turn after one
 *    that filled the window is refused as an overflow, not hung, and the one
 *    after that works on the history the window-full turn left.
 *
 * Review fixes of #1023: a session retired while another one generates is
 * closed later, never dropped (every clone and snapshot is closed exactly
 * once by the time its session closes); a live session that no longer clones
 * is replaced by a clone of the snapshot, or the input fails; a wait that runs
 * out fails the input; a silent turn that cannot be checked is an error.
 */
class MediaPipeSessionGateWaitTest {

    /**
     * A MediaPipe session. [wedged] is the state a decode that hit the window
     * leaves: its next generation never reports anything. A clone is a new,
     * healthy one; every call of every clone is logged in [calls].
     */
    private class Fake(
        val calls: CopyOnWriteArrayList<String> = CopyOnWriteArrayList(),
        /** A close fails while any session of the engine generates, as in MediaPipe. */
        val engineIdle: () -> Boolean = { true },
    ) {
        var wedged = false
        val chunks = CopyOnWriteArrayList<String>()
        val closes = AtomicInteger()
        val closeAttempts = AtomicInteger()
        /** What the next clones throw, in order (a clone taken while busy, a dead session). */
        val cloneThrows = ConcurrentLinkedQueue<Throwable>()
        /** What the next token counts throw, in order. */
        val sizeThrows = ConcurrentLinkedQueue<Throwable>()
        /** Every count asked of MediaPipe, refused ones included. */
        val sizeAttempts = AtomicInteger()
        /** Runs inside every clone of this session: another session starting to generate. */
        var onClone: (() -> Unit)? = null
        /** The clones this session makes cannot be closed (the probe's close fails). */
        var clonesFailToClose = false
        var failToClose = false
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
                    "addQueryChunk" -> {
                        calls.add("chunk:${inv.arguments[0]}"); chunks.add(inv.arguments[0] as String); null
                    }
                    "close" -> {
                        closeAttempts.incrementAndGet()
                        if (failToClose) throw IllegalStateException("Failed to close the session")
                        if (!engineIdle()) {
                            throw IllegalStateException("Previous invocation still processing. Wait for done=true.")
                        }
                        closes.incrementAndGet(); null
                    }
                    "cancelGenerateResponseAsync" -> { calls.add("cancel"); null }
                    "sizeInTokens" -> {
                        // MediaPipe refuses a count while any session of the
                        // engine generates (validateState, as the clone).
                        sizeAttempts.incrementAndGet()
                        sizeThrows.poll()?.let { throw it }
                        if (!engineIdle()) throw IllegalStateException(BUSY)
                        calls.add("size"); 7
                    }
                    "cloneSession" -> {
                        calls.add("clone")
                        onClone?.invoke()
                        cloneThrows.poll()?.let { throw it }
                        Fake(calls, engineIdle).also {
                            it.failToClose = clonesFailToClose
                            clones.add(it)
                        }.mock
                    }
                    else -> null
                }
            })
    }

    private fun session(f: Fake, gate: SessionGate, waitMs: Long = 120_000L) = MediaPipeSession(
        SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(), f.mock, gate,
        waitMs,
    )

    private fun Fake.family(): List<Fake> = listOf(this) + clones.flatMap { it.family() }

    /** Every session the family ever made was closed, once. */
    private fun assertEachClosedOnce(root: Fake) {
        root.family().forEachIndexed { i, f -> assertEquals("session #$i of the family", 1, f.closes.get()) }
    }

    private val busy = BUSY

    private companion object {
        const val BUSY = "Previous invocation still processing. Wait for done=true."
    }

    /** One ordinary turn on [s]: its input, a reply, and the work after it. The
     *  session the turn ran on is [live]'s newest clone. */
    private fun turn(s: MediaPipeSession, live: Fake, text: String = "q", silent: Boolean = false): Fake {
        s.addQueryChunk(text)
        val on = live.clones.last()
        val settled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ _, _ -> }, { settled.countDown() }, {})
        // 0.10.35's order: the lock goes, the future is set, then done.
        on.nextFuture.set("r")
        if (silent) on.listener!!.run(null, true) else on.listener!!.run("r", true)
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))
        return on
    }

    /** Waits until [t] is parked (in the gate's idle wait), which is what the
     *  tests need to know before they act. */
    private fun awaitParked(t: Thread) {
        val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (t.state != Thread.State.TIMED_WAITING && t.state != Thread.State.WAITING) {
            assertTrue("the thread never parked", System.nanoTime() < end)
            Thread.sleep(1)
        }
    }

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
        val adder = thread(name = "b-add") {
            try { sb.addQueryChunk("B prompt") } catch (t: Throwable) { addFailure.set(t) }
            added.countDown()
        }
        // B's add is now parked on the engine, not on a lock.
        awaitParked(adder)
        assertEquals("B must not clone while A generates", 0, b.calls.count { it == "clone" })

        val others = CountDownLatch(1)
        thread(name = "b-cancel") { sb.cancelGeneration(); others.countDown() }
        assertTrue(
            "cancel of B blocked behind its snapshot wait (session lock held)",
            others.await(5, TimeUnit.SECONDS),
        )

        // A ends: B's add goes through, after a clone taken on the idle engine.
        val aTurn = (listOf(a) + a.clones).first { it.listener != null }
        aTurn.nextFuture.set("done")
        aTurn.listener!!.run("done", true)
        assertTrue("B's add never finished", added.await(10, TimeUnit.SECONDS))
        assertEquals(null, addFailure.get())
        assertEquals(1, b.calls.count { it == "clone" })
        assertTrue(b.calls.indexOf("clone") < b.calls.indexOf("chunk:B prompt"))
        sa.close()
        sb.close()
        assertEachClosedOnce(a)
        assertEachClosedOnce(b)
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
        turn1.nextFuture.set("1 2 3 4 5")
        turn1.listener!!.run("4 5", true)      // decode reached the window; MediaPipe says done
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

        // The history is kept: the turn after the refusal goes on the session
        // the full turn left, and it works.
        s.addQueryChunk("what did I ask first?")
        val resumedOn = turn1.clones.last()
        assertTrue("the next turn ran on the refused session", resumedOn !== turn2)
        assertEquals(listOf("what did I ask first?"), resumedOn.chunks)
        assertEquals("the refused session was not closed", 1, turn2.closes.get())
        s.close()
        assertEachClosedOnce(f)
    }

    // A1. Another session starts generating right after a turn's clone, so the
    // snapshot of the turn before cannot be closed then. It must be closed at
    // the next chance, not dropped: with a turn per rotation this would orphan
    // a full KV cache every time.
    @Test(timeout = 60_000)
    fun aSnapshotThatCannotBeClosedWhileAnotherSessionGeneratesIsClosedLater() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)

        val c1 = turn(s, f)                    // snapshot = f, live = c1
        c1.onClone = { gate.begin() }          // another session starts as turn 2 clones
        val c2 = turn(s, c1)                   // retires f (busy: stays open)
        assertEquals("the retired snapshot was closed while the engine was busy", 0, f.closes.get())
        gate.end()                             // the other session is done
        turn(s, c2)                            // the next refresh closes what is retired
        val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (f.closes.get() == 0 && System.nanoTime() < end) Thread.sleep(5)
        assertEquals("the retired snapshot was dropped, not closed", 1, f.closes.get())
        s.close()
        assertEachClosedOnce(f)
        assertTrue(gate.awaitIdle(1_000))
    }

    /** Waits for the closes the engine's idle point does on its worker. */
    private fun awaitAllClosedOnce(root: Fake) {
        val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (root.family().any { it.closes.get() == 0 } && System.nanoTime() < end) Thread.sleep(5)
        assertEachClosedOnce(root)
    }

    // close() while another session generates: every close fails then, and the
    // sessions must not be dropped; the engine's idle point closes them, once.
    @Test(timeout = 60_000)
    fun closeWhileAnotherSessionGeneratesLeaksNothing() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)
        val c1 = turn(s, f)
        c1.onClone = { gate.begin() }
        turn(s, c1)                            // the other session is generating from here on
        s.close()
        assertEquals("closed while the engine was busy", 0, f.family().sumOf { it.closes.get() })
        gate.end()                             // the engine goes idle
        awaitAllClosedOnce(f)
    }

    // The probe clone is the only reference to a healthy clone; if the engine
    // starts generating before it is closed, it is closed later, not dropped.
    @Test(timeout = 60_000)
    fun aProbeCloneThatCannotBeClosedWhileTheEngineIsBusyIsClosedLater() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)
        s.addQueryChunk("q")
        val on = f.clones.last()
        on.onClone = { gate.begin() }          // another session starts as the probe clones
        val ends = CopyOnWriteArrayList<String>()
        val settled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ t, d -> if (d) ends.add(t) }, { settled.countDown() }, {})
        on.nextFuture.set("")
        on.listener!!.run(null, true)
        assertTrue(settled.await(10, TimeUnit.SECONDS))
        assertEquals(listOf(""), ends.toList())
        gate.end()
        s.close()
        awaitAllClosedOnce(f)
    }

    // A close that fails for a reason other than a busy engine is not retried
    // every turn.
    @Test(timeout = 60_000)
    fun aPermanentlyFailingCloseIsNotRetriedEveryTurn() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        f.failToClose = true
        val s = session(f, gate)
        val c1 = turn(s, f)
        val c2 = turn(s, c1)                   // retires f: one attempt, fails for good
        val c3 = turn(s, c2)
        turn(s, c3)
        assertEquals(1, f.closeAttempts.get())
    }

    // The last end() runs between release()'s decision that the engine is busy
    // and the session being queued: it must still see the session, or the
    // session stays open until some later generation.
    @Test(timeout = 60_000)
    fun aFinalEndBetweenTheBusyDecisionAndTheQueueStillClosesTheSession() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        gate.begin()
        var ender: Thread? = null
        gate.afterBusyDecision = {
            ender = thread(name = "ender") { gate.end() }
            ender!!.join(300)                  // done at once if end() is not held off by release
        }
        gate.release(f.mock)
        ender!!.join(10_000)
        val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (f.closes.get() == 0 && System.nanoTime() < end) Thread.sleep(5)
        assertEquals("the session was left open by a lost wakeup", 1, f.closes.get())
    }

    // The busy message prints seconds the same way in every locale.
    @Test(timeout = 60_000)
    fun theBusyMessageIsLocaleIndependent() {
        val saved = java.util.Locale.getDefault()
        java.util.Locale.setDefault(java.util.Locale.GERMANY)
        try {
            val gate = SessionGate()
            val s = session(Fake(), gate, waitMs = 200)
            gate.begin()
            val failure = runCatching { s.addQueryChunk("hello") }.exceptionOrNull()
            assertTrue("got ${failure?.message}", failure!!.message!!.contains("0.2 s"))
            gate.end()
        } finally {
            java.util.Locale.setDefault(saved)
        }
    }

    // C3. A refused turn restores the snapshot and closes the dead session; if
    // another session generates then, the close fails and the dead session must
    // stay on the list instead of leaking.
    @Test(timeout = 60_000)
    fun aDeadSessionClosedWhileAnotherGeneratesIsNotLeaked() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)

        s.addQueryChunk("too long")
        val dead = f.clones.last()
        dead.generateThrows = IllegalStateException("Failed to predict async: %sOUT_OF_RANGE: Input is too long")
        gate.begin()                           // another session is generating
        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ _, _ -> }, { settled.countDown() }, { refusal.set(it) })
        assertTrue(settled.await(10, TimeUnit.SECONDS))
        assertTrue("expected the overflow, got ${refusal.get()}", refusal.get() is ContextOverflowException)
        gate.end()
        s.close()
        awaitAllClosedOnce(f)
    }

    // A2. The session the last turn left no longer clones. The input must go to
    // a clone of the snapshot, the dead one is closed, and nothing runs on the
    // dead session.
    @Test(timeout = 60_000)
    fun aLiveSessionThatNoLongerClonesIsReplacedByACloneOfTheSnapshot() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)
        val c1 = turn(s, f, "Alice")
        c1.cloneThrows.add(IllegalStateException("Failed to clone session: Graph has errors"))

        s.addQueryChunk("Bob")
        assertEquals("the input went to the dead session", emptyList<String>(), c1.chunks.drop(1))
        val c2 = f.clones.last()
        assertTrue("the turn did not start from the snapshot", c2 !== c1)
        assertEquals(listOf("Bob"), c2.chunks)
        assertEquals("the dead session was not closed", 1, c1.closes.get())
        s.close()
        assertEachClosedOnce(f)
    }

    // A2. No snapshot to clone from: the input fails with an error, and nothing
    // runs on the session.
    @Test(timeout = 60_000)
    fun aLiveSessionThatNoLongerClonesAndHasNoSnapshotFailsTheInput() {
        val gate = SessionGate()
        val f = Fake()
        f.cloneThrows.add(IllegalStateException("Failed to clone session: Graph has errors"))
        val s = session(f, gate)

        val failure = runCatching { s.addQueryChunk("hello") }.exceptionOrNull()
        assertTrue("expected an error, got $failure", failure is IllegalStateException)
        assertEquals("the input ran on a session that cannot be put back", emptyList<String>(), f.chunks)
    }

    // A3. The wait for the engine runs out: the input fails, with an error that
    // reaches the caller; no clone is taken and nothing is added. A later input,
    // once the engine is idle, works.
    @Test(timeout = 60_000)
    fun aWaitThatRunsOutFailsTheInputInsteadOfRunningUnprotected() {
        val gate = SessionGate()
        val f = Fake()
        val s = session(f, gate, waitMs = 200)
        gate.begin()                           // another session generates, and keeps doing so

        val failure = runCatching { s.addQueryChunk("hello") }.exceptionOrNull()
        assertTrue("expected an error, got $failure", failure is IllegalStateException)
        assertTrue("the message shows the real wait: ${failure?.message}", failure!!.message!!.contains("0.2 s"))
        assertEquals(0, f.calls.count { it == "clone" })
        assertEquals(emptyList<String>(), f.chunks)

        gate.end()
        s.addQueryChunk("hello again")
        assertEquals(listOf("hello again"), f.clones.last().chunks)
    }

    // A3. The engine starts generating between the wait and the clone, twice:
    // the second BUSY fails the input, it does not run without a snapshot.
    @Test(timeout = 60_000)
    fun aSecondBusyCloneFailsTheInput() {
        val gate = SessionGate()
        val f = Fake()
        f.cloneThrows.add(IllegalStateException(busy))
        f.cloneThrows.add(IllegalStateException(busy))
        val s = session(f, gate)

        val failure = runCatching { s.addQueryChunk("hello") }.exceptionOrNull()
        assertTrue("expected an error, got $failure", failure is IllegalStateException)
        assertEquals(emptyList<String>(), f.chunks)
        assertEquals(2, f.calls.count { it == "clone" })
    }

    // B1. A turn with no text, while the engine is still busy after the wait:
    // nothing says the session is alive, so the turn is an error, not an empty
    // success.
    @Test(timeout = 60_000)
    fun aSilentTurnThatCannotBeCheckedIsAnErrorNotASuccess() {
        val gate = SessionGate()
        val f = Fake()
        val s = session(f, gate, waitMs = 200)
        s.addQueryChunk("q")
        val on = f.clones.last()
        val refusal = AtomicReference<Throwable?>(null)
        val ends = CopyOnWriteArrayList<String>()
        val settled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ t, d -> if (d) ends.add(t) }, { settled.countDown() }, { refusal.set(it) })
        gate.begin()                           // another session generates
        on.nextFuture.set("")
        on.listener!!.run(null, true)
        assertTrue(settled.await(10, TimeUnit.SECONDS))
        gate.end()

        assertTrue("expected an error, got ${refusal.get()}", refusal.get() is IllegalStateException)
        assertEquals("the empty turn was reported as a success", emptyList<String>(), ends.toList())
    }

    // C2. The probe's clone is healthy; a failure to close it says nothing about
    // the session.
    @Test(timeout = 60_000)
    fun aProbeCloneThatFailsToCloseIsNotADeadSession() {
        val gate = SessionGate()
        val f = Fake()
        val s = session(f, gate)
        s.addQueryChunk("q")
        val on = f.clones.last()
        on.clonesFailToClose = true
        val refusal = AtomicReference<Throwable?>(null)
        val ends = CopyOnWriteArrayList<String>()
        val settled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ t, d -> if (d) ends.add(t) }, { settled.countDown() }, { refusal.set(it) })
        on.nextFuture.set("")
        on.listener!!.run(null, true)
        assertTrue(settled.await(10, TimeUnit.SECONDS))

        assertNull("a probe close failure is not a session failure: ${refusal.get()}", refusal.get())
        assertEquals(listOf(""), ends.toList())
    }

    // C1. A closed session takes no input and closes nothing twice.
    @Test(timeout = 60_000)
    fun aClosedSessionTakesNoInputAndClosesOnce() {
        val gate = SessionGate()
        val f = Fake()
        val s = session(f, gate)
        s.close()
        s.close()
        val failure = runCatching { s.addQueryChunk("late") }.exceptionOrNull()
        assertTrue("expected an error, got $failure", failure is IllegalStateException)
        assertEquals(1, f.closes.get())
        assertEquals(0, f.calls.count { it == "clone" })
    }

    // C5. The engine is closing: its worker is gone, so the work after the turn
    // cannot run. The turn still ends (settled, with an error), instead of
    // never.
    @Test(timeout = 60_000)
    fun aTurnEndingAfterTheWorkerIsGoneStillSettles() {
        val gate = SessionGate()
        val f = Fake()
        val s = session(f, gate)
        s.addQueryChunk("q")
        val on = f.clones.last()
        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        s.generateResponseAsyncTagged({ _, _ -> }, { settled.countDown() }, { refusal.set(it) })
        gate.shutdown()
        on.nextFuture.set("r")
        on.listener!!.run("r", true)
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))
        assertTrue("expected an error, got ${refusal.get()}", refusal.get() != null)
    }

    /** Counts on [s] on a thread of its own; [result] gets the count or the error. */
    private fun countOn(s: MediaPipeSession, result: AtomicReference<Any?>, done: CountDownLatch) =
        thread(name = "count") {
            try { result.set(s.sizeInTokens("x")) } catch (t: Throwable) { result.set(t) }
            done.countDown()
        }

    /** Starts a generation on [s] and returns the session it runs on. */
    private fun generating(s: MediaPipeSession, live: Fake): Fake {
        s.addQueryChunk("A prompt")
        s.generateResponseAsyncTagged({ _, _ -> }, {}, {})
        return (listOf(live) + live.clones).first { it.listener != null }
    }

    private fun Fake.finish() {
        nextFuture.set("done")
        listener!!.run("done", true)
    }

    // A count on B while A generates waits for A, as B's input does, instead
    // of failing with MediaPipe's "Previous invocation still processing".
    @Test(timeout = 60_000)
    fun aCountWaitsForAnotherSessionsGeneration() {
        val gate = SessionGate()
        val a = Fake(engineIdle = { gate.awaitIdle(0) })
        val b = Fake(engineIdle = { gate.awaitIdle(0) })
        val sb = session(b, gate)
        val aTurn = generating(session(a, gate), a)

        val result = AtomicReference<Any?>(null)
        val done = CountDownLatch(1)
        awaitParked(countOn(sb, result, done))
        assertEquals("B counted while A generates: ${result.get()}", 1L, done.count)
        assertEquals("B asked MediaPipe while A generates", 0, b.sizeAttempts.get())
        aTurn.finish()
        assertTrue("the count never finished", done.await(10, TimeUnit.SECONDS))
        assertEquals(7, result.get())
    }

    // The count after a reply, in 0.10.35's order: the lock is released and
    // the future set (the gate ends) before done reaches Dart, so the count
    // that done triggers finds the engine idle.
    @Test(timeout = 60_000)
    fun aCountAfterTheReplyFindsTheEngineIdle() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)
        val on = generating(s, f)
        on.finish()
        assertEquals(7, s.sizeInTokens("x"))
    }

    // Defensive, not 0.10.35's order: a done that reaches Dart before the
    // turn's future, which ends the gate. The count waits for its own turn's
    // end and does not deadlock.
    @Test(timeout = 60_000)
    fun aCountAfterADoneBeforeTheFutureWaitsForTheTurnsOwnEnd() {
        val gate = SessionGate()
        val f = Fake(engineIdle = { gate.awaitIdle(0) })
        val s = session(f, gate)
        val on = generating(s, f)
        on.listener!!.run("r", true)           // the reply is out, the future not yet set

        val result = AtomicReference<Any?>(null)
        val done = CountDownLatch(1)
        awaitParked(countOn(s, result, done))
        on.nextFuture.set("r")
        assertTrue("the count after the reply never finished", done.await(10, TimeUnit.SECONDS))
        assertEquals(7, result.get())
    }

    // A generation that starts between the wait and the count: the count
    // waits again instead of failing.
    @Test(timeout = 60_000)
    fun aCountThatMeetsANewGenerationWaitsAgain() {
        val gate = SessionGate()
        val f = Fake()
        f.sizeThrows.add(IllegalStateException(BUSY))
        assertEquals(7, session(f, gate).sizeInTokens("x"))
    }

    // The session closes while its count waits: the close wakes the count,
    // which fails at once, without waiting for the engine, and never reaches
    // the closed session.
    @Test(timeout = 60_000)
    fun aCountWaitingWhenTheSessionClosesFailsAtOnceWithoutCounting() {
        val gate = SessionGate()
        val a = Fake(engineIdle = { gate.awaitIdle(0) })
        val b = Fake(engineIdle = { gate.awaitIdle(0) })
        val sb = session(b, gate)
        val aTurn = generating(session(a, gate), a)

        val result = AtomicReference<Any?>(null)
        val done = CountDownLatch(1)
        awaitParked(countOn(sb, result, done))
        sb.close()
        assertTrue("the close did not wake the count", done.await(5, TimeUnit.SECONDS))
        val failure = result.get()
        assertTrue(
            "expected the closed session's error, got $failure",
            failure is IllegalStateException && failure.message == "The session is closed",
        )
        assertEquals(0, b.sizeAttempts.get())
        aTurn.finish()
    }

    // A generation that does not end within the wait fails the count with
    // the engine's state, as an input that waited as long.
    @Test(timeout = 60_000)
    fun aCountWhoseWaitRunsOutFails() {
        val gate = SessionGate()
        val a = Fake(engineIdle = { gate.awaitIdle(0) })
        val b = Fake(engineIdle = { gate.awaitIdle(0) })
        val sb = session(b, gate, waitMs = 50)
        generating(session(a, gate), a)
        val failure = runCatching { sb.sizeInTokens("x") }.exceptionOrNull()
        assertTrue(
            "expected the busy error, got $failure",
            failure is IllegalStateException && failure.message!!.contains("still generating"),
        )
        assertEquals(0, b.sizeAttempts.get())
    }
}
