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
import org.mockito.Mockito.never
import org.mockito.Mockito.times
import org.mockito.Mockito.verify
import org.mockito.invocation.InvocationOnMock
import org.mockito.stubbing.Answer
import java.util.concurrent.ConcurrentLinkedDeque
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * The two arms of the refusal race (#882), on a JVM fake.
 *
 * MediaPipe reports a refused input in one of two ways, depending on whether
 * the async predict started before the graph rejected the chunk: the call
 * throws `OUT_OF_RANGE`, or the turn settles with no text and the session is
 * dead afterwards. Both have to end as [ContextOverflowException], with the
 * session put back to the one the turn started from, and a turn that wrote
 * text has to leave the session alone.
 *
 * The work after a turn runs on [SessionGate.worker], as it does on a device
 * (a clone on MediaPipe's callback thread never returns), so every test waits
 * for `onSettled` before it asserts anything.
 *
 * The fake answers `generateResponseAsync` and `cloneSession` by name rather
 * than through argument matchers, because a matcher's null trips Kotlin's
 * check on a non-null parameter.
 */
class MediaPipeSessionOverflowTest {

    /** What `generateResponseAsync` hands back, and what it throws instead. */
    private var nextFuture: SettableFuture<String> = SettableFuture.create()
    private var generateThrows: Throwable? = null

    /** What each `cloneSession()` call answers, in order; running out means
     *  the session is dead. The worker and the test thread both touch it. */
    private val clones = ConcurrentLinkedDeque<() -> Any>()

    /** The listener the session handed MediaPipe, so a turn can be settled. */
    private var listener: ProgressListener<String>? = null

    private val live: LlmInferenceSession =
        mock(LlmInferenceSession::class.java, Answer { invocation: InvocationOnMock ->
            when (invocation.method.name) {
                "generateResponseAsync" -> {
                    @Suppress("UNCHECKED_CAST")
                    listener = invocation.arguments[0] as ProgressListener<String>
                    generateThrows?.let { throw it }
                    nextFuture
                }
                "cloneSession" -> clones.pollFirst()?.invoke()
                    // A refused session throws OUT_OF_RANGE when cloned; that
                    // is the only clone failure that means the session is dead.
                    ?: throw IllegalStateException(
                        "Failed to clone session: %sOUT_OF_RANGE: " +
                            "CalculatorGraph::Run() failed: Graph has errors",
                    )
                else -> null
            }
        })

    /** What the session's own `cloneSession()` answers after the first turn's
     *  clone, in order; running out gives a plain mock. */
    private val snapshotClones = ConcurrentLinkedDeque<() -> Any>()
    private var firstTurnClone = true

    /**
     * The session the model hands over. Every turn runs on a clone of the
     * session as the last turn left it, and this one is what the clone was
     * taken from, so it is also what a refused turn goes back to: its first
     * clone is [live], the session the tests drive.
     */
    private val snapshot: LlmInferenceSession =
        mock(LlmInferenceSession::class.java, Answer { invocation: InvocationOnMock ->
            when (invocation.method.name) {
                "cloneSession" ->
                    if (firstTurnClone) {
                        firstTurnClone = false
                        live
                    } else {
                        snapshotClones.pollFirst()?.invoke() ?: mock(LlmInferenceSession::class.java)
                    }
                else -> null
            }
        })

    private val gate = SessionGate()

    private fun session(first: LlmInferenceSession = snapshot) = MediaPipeSession(
        SessionConfig(),
        FlowFactory.createSharedFlow(),
        FlowFactory.createSharedFlow(),
        first,
        gate,
    )

    /** Runs a turn and waits for the work after it, which is on the worker. */
    private fun turn(
        session: MediaPipeSession,
        onResult: (String, Boolean) -> Unit = { _, _ -> },
        onRefusal: (Throwable) -> Unit = {},
    ) {
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = onResult,
            onSettled = { settled.countDown() },
            onRefusal = onRefusal,
        )
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))
    }

    @Test
    fun `a turn that settles with no text on a dead session is a context limit, and the session it started from comes back`() {
        // The turn runs on a clone of the session (the first one); the probe at
        // the settle is what a dead session throws on, so none is left to answer.
        val restored = mock(LlmInferenceSession::class.java)
        snapshotClones.addLast { restored }
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        var emptyEnd = false
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (text.isEmpty() && done) emptyEnd = true },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )

        // No token, then the future completes: the probe finds it dead.
        listener!!.run(null, true)
        nextFuture.set("")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertTrue("expected a refusal, got ${refusal.get()}", refusal.get() is ContextOverflowException)
        // The empty done is the refusal, not the end of an empty turn.
        assertTrue("the empty done reached the caller as a turn end", !emptyEnd)
        verify(live).close()
        // The session the turn started from is the session now: the next
        // input goes to a clone of it, not to the dead one.
        session.addQueryChunk("Q2")
        verify(restored).addQueryChunk("Q2")
        verify(live, never()).addQueryChunk("Q2")
    }

    @Test
    fun `an empty done on a session that is still alive ends the turn empty`() {
        // The probe's clone answers: the session is alive, so the turn is a
        // plain empty one and its done is sent once the probe is done.
        clones.addLast { mock(LlmInferenceSession::class.java) }
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        val ends = mutableListOf<String>()
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (done) ends.add(text) },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )

        listener!!.run(null, true)
        nextFuture.set("")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertNull(refusal.get())
        assertEquals(listOf(""), ends)
        verify(live, never()).close()
    }

    @Test
    fun `a clone that fails because the engine is busy is not a refusal`() {
        val session = session()
        session.addQueryChunk("Q1")

        // The probe's clone is the second one, and it fails the way a healthy
        // session fails while another session of the engine generates.
        clones.addLast {
            throw IllegalStateException("Previous invocation still processing. Wait for done=true.")
        }
        val refusal = AtomicReference<Throwable?>(null)
        val ends = mutableListOf<String>()
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (done) ends.add(text) },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )
        listener!!.run(null, true)
        nextFuture.set("")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertNull("a busy engine is not a context limit", refusal.get())
        assertEquals(listOf(""), ends)
        verify(live, never()).close()
    }

    @Test
    fun `a done that arrives after the future still ends the turn`() {
        // The probe's clone answers, so the turn is a plain empty one.
        clones.addLast { mock(LlmInferenceSession::class.java) }
        val session = session()
        session.addQueryChunk("Q1")

        val ends = mutableListOf<String>()
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (done) ends.add(text) },
            onSettled = { settled.countDown() },
            onRefusal = { },
        )

        // 0.10.35 sets the future before the listener reports done, and the
        // worker can get there first: it has to wait for the done, or the turn
        // streams and never ends (measured: 5 of 120 turns).
        nextFuture.set("")
        Thread.sleep(200)
        listener!!.run(null, true)
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertEquals(listOf(""), ends)
    }

    @Test
    fun `a text turn whose done carries no text still ends`() {
        clones.addLast { mock(LlmInferenceSession::class.java) }
        val session = session()
        session.addQueryChunk("Q1")

        val chunks = mutableListOf<String>()
        val ends = mutableListOf<String>()
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done ->
                chunks.add(text)
                if (done) ends.add(text)
            },
            onSettled = { settled.countDown() },
            onRefusal = { },
        )

        listener!!.run("hi", false)
        nextFuture.set("hi")
        Thread.sleep(200)
        listener!!.run(null, true)
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertEquals(listOf("hi", ""), chunks)
        assertEquals(listOf(""), ends)
    }

    @Test
    fun `a synchronous OUT_OF_RANGE is the same refusal`() {
        generateThrows = IllegalStateException(
            "Failed to predict async: %sOUT_OF_RANGE: Graph has errors: " +
                "Input is too long for the model to process: current_step(449) " +
                "+ input_size(94) was not less than maxTokens(512)",
        )
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        turn(session, onRefusal = { refusal.set(it) })

        assertTrue("expected a refusal, got ${refusal.get()}", refusal.get() is ContextOverflowException)
        verify(live).close()
    }

    @Test
    fun `a failure that is not a refusal stays the engine's own error`() {
        generateThrows = IllegalStateException("Failed to predict async: INTERNAL: decode failed")
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        // A failure that is not a refusal keeps its own error: it leaves
        // startAsync on the calling thread, which is where a caller sees it.
        val thrown = runCatching {
            session.generateResponseAsyncTagged(
                onResult = { _, _ -> },
                onSettled = { settled.countDown() },
                onRefusal = { refusal.set(it) },
            )
        }.exceptionOrNull()
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertNull("a decode failure is not a context limit", refusal.get())
        assertTrue("expected the engine's own error, got $thrown", thrown is IllegalStateException)
        verify(live, never()).close()
    }

    @Test
    fun `a refusal in a later turn goes back to the session the turn before left`() {
        // Each turn runs on a clone of the session as the last turn left it.
        // The refusal in the second turn has to go back to the session the
        // first turn left (here [live]), not to the one before the first turn
        // (it carries none of that conversation, so restoring it throws the
        // whole history away, which is what a real session did before this
        // was fixed).
        val secondTurnSession = mock(
            LlmInferenceSession::class.java,
            Answer { invocation: InvocationOnMock ->
                if (invocation.method.name == "generateResponseAsync") {
                    throw IllegalStateException(
                        "Input is too long for the model to process: current_step(48) " +
                            "+ input_size(625) was not less than maxTokens(512)",
                    )
                }
                null
            },
        )
        val afterRefusal: LlmInferenceSession = mock(LlmInferenceSession::class.java)
        clones.addLast { secondTurnSession }
        clones.addLast { afterRefusal }
        val session = session()

        session.addQueryChunk("My name is Alice.")
        val firstRefusal = AtomicReference<Throwable?>(null)
        val first = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = { first.countDown() },
            onRefusal = { firstRefusal.set(it) },
        )
        listener!!.run("Hello Alice", true)
        nextFuture.set("Hello Alice")
        assertTrue("the turn never settled", first.await(10, TimeUnit.SECONDS))
        assertNull(firstRefusal.get())

        // The next turn does not fit, and MediaPipe refuses it in the call.
        session.addQueryChunk("Q2")
        val refusal = AtomicReference<Throwable?>(null)
        turn(session, onRefusal = { refusal.set(it) })

        assertTrue("expected a refusal, got ${refusal.get()}", refusal.get() is ContextOverflowException)
        verify(secondTurnSession).close()
        // The next input goes to a clone of the session the first turn left,
        // which is [live], not to the one the first turn started from.
        session.addQueryChunk("What is my name?")
        verify(afterRefusal).addQueryChunk("What is my name?")
        verify(snapshot, never()).addQueryChunk("What is my name?")
        // One clone per turn: the bug was that the second turn reused the first
        // turn's clone and never took its own.
        verify(live, times(2)).cloneSession()
    }

    @Test
    fun `a turn that wrote text leaves the session as it is`() {
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )
        listener!!.run("Hello", true)
        nextFuture.set("Hello")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertNull(refusal.get())
        verify(live, never()).close()
        // Only the clone the turn started on: no probe, because the turn wrote text.
        verify(live, never()).cloneSession()
    }

    @Test
    fun `the blocking call reports the refusal instead of calling predictSync`() {
        val session = session()
        session.addQueryChunk("Q1")

        // MediaPipe's blocking predictSync aborts the process on a refused
        // input, so the session never calls it: the async call plus a wait is
        // what answers here, and the fake throws the refusal from that call.
        generateThrows = IllegalStateException(
            "Input is too long for the model to process: current_step(48) " +
                "+ input_size(625) was not less than maxTokens(512)",
        )
        var thrown: Throwable? = null
        val worker = Thread {
            thrown = runCatching { session.generateResponse() }.exceptionOrNull()
        }
        worker.start()
        worker.join(10_000)

        assertTrue("expected a refusal, got $thrown", thrown is ContextOverflowException)
        verify(live, never()).generateResponse()
    }

    @Test
    fun `a snapshot is retaken when the next turn starts before the worker settles the last one`() {
        val second = mock(LlmInferenceSession::class.java)
        clones.addLast { second }
        val session = session()
        session.addQueryChunk("My name is Alice.")

        // Hold the worker, so the work after turn 1 has not run when turn 2's
        // first chunk arrives: that is the window the old code left open.
        val hold = CountDownLatch(1)
        gate.worker.execute { hold.await() }
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = { settled.countDown() },
            onRefusal = {},
        )
        listener!!.run("Hello Alice", true)
        nextFuture.set("Hello Alice")

        session.addQueryChunk("Remember: my cat is Tom.")
        hold.countDown()
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        // Two snapshots: the second turn started on a clone of the session as
        // turn 1 left it, instead of running on the state from before turn 1.
        verify(snapshot, times(1)).cloneSession()
        verify(live, times(1)).cloneSession()
        verify(second).addQueryChunk("Remember: my cat is Tom.")
    }

    @Test
    fun `a dead session with no snapshot ends the turn as an error, not an empty success`() {
        // The snapshot cannot be taken, for a reason that is not the busy
        // marker, and the probe then reports the dead session the way #882 saw
        // it (OUT_OF_RANGE on the clone).
        clones.addLast { throw IllegalStateException("RET_CHECK failed: llm_resource_manager") }
        val session = session(first = live)
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        var emptyEnd = false
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (text.isEmpty() && done) emptyEnd = true },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )
        listener!!.run(null, true)
        nextFuture.set("")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        val error = refusal.get()
        assertTrue("expected an error, got $error", error is IllegalStateException)
        assertTrue("a dead session with nothing to restore is not a context limit",
            error !is ContextOverflowException)
        assertTrue("the empty done reached the caller as a turn end", !emptyEnd)
    }

    @Test
    fun `a clone that fails for a reason other than the window ends the turn as an error`() {
        // "Graph has errors" is the dead session #882 reported; it carries no
        // OUT_OF_RANGE, so it is not the window's refusal.
        clones.addLast { throw IllegalStateException("Failed to clone session: Graph has errors") }
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        var emptyEnd = false
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (text.isEmpty() && done) emptyEnd = true },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )
        listener!!.run(null, true)
        nextFuture.set("")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        val error = refusal.get()
        assertTrue("expected an error, got $error", error is IllegalStateException)
        assertTrue("only the window is a context limit", error !is ContextOverflowException)
        assertTrue("the empty done reached the caller as a turn end", !emptyEnd)
        verify(live, never()).close()
    }

    @Test
    fun `a future that fails before the done ends the turn as an error`() {
        // The probe would find the session alive, so without looking at the
        // future the turn would end as an empty success.
        clones.addLast { mock(LlmInferenceSession::class.java) }
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        var emptyEnd = false
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            onResult = { text, done -> if (text.isEmpty() && done) emptyEnd = true },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )
        nextFuture.setException(RuntimeException("native generation failed: INTERNAL"))
        assertTrue("the turn never settled", settled.await(20, TimeUnit.SECONDS))

        assertEquals("native generation failed: INTERNAL", refusal.get()?.message)
        assertTrue("the empty done reached the caller as a turn end", !emptyEnd)
    }

    @Test
    fun `a failure in the work after a turn reaches the caller as an error`() {
        clones.addLast { mock(LlmInferenceSession::class.java) }
        val session = session()
        session.addQueryChunk("Q1")

        val refusal = AtomicReference<Throwable?>(null)
        val settled = CountDownLatch(1)
        session.generateResponseAsyncTagged(
            // The caller's own sink throws while the turn ends.
            onResult = { _, _ -> throw RuntimeException("sink failed") },
            onSettled = { settled.countDown() },
            onRefusal = { refusal.set(it) },
        )
        listener!!.run(null, true)
        nextFuture.set("")
        assertTrue("the turn never settled", settled.await(10, TimeUnit.SECONDS))

        assertEquals("sink failed", refusal.get()?.message)
    }
}
