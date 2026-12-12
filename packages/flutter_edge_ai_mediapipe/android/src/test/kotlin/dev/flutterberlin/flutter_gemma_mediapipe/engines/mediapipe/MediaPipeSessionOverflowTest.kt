package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.Mockito.`when`
import org.mockito.Mockito.mock
import org.mockito.Mockito.never
import org.mockito.Mockito.times
import org.mockito.Mockito.verify
import org.mockito.invocation.InvocationOnMock
import org.mockito.stubbing.Answer

/**
 * The two arms of the refusal race (#882), on a JVM fake.
 *
 * MediaPipe reports a refused input in one of two ways, depending on whether
 * the async predict started before the graph rejected the chunk: the call
 * throws `OUT_OF_RANGE`, or the turn settles with no text and the session is
 * dead afterwards. Both have to end as [ContextOverflowException], with the
 * session put back to the clone taken before the turn, and a turn that wrote
 * text has to leave the session alone.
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
     *  the session is dead. */
    private val clones = ArrayDeque<() -> Any>()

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
                "cloneSession" ->
                    if (clones.isEmpty()) {
                        throw IllegalStateException("Graph has errors")
                    } else {
                        clones.removeFirst()()
                    }
                else -> null
            }
        })

    private val snapshot: LlmInferenceSession = mock(LlmInferenceSession::class.java)

    private fun session() = MediaPipeSession(
        SessionConfig(),
        FlowFactory.createSharedFlow(),
        FlowFactory.createSharedFlow(),
        live,
    )

    @Test
    fun `a turn that settles with no text on a dead session is a context limit, and the clone becomes the session`() {
        // The snapshot is taken at the first chunk; the probe at the settle is
        // what a dead session throws on, so only one clone is left to answer.
        clones.addLast { snapshot }
        val session = session()
        session.addQueryChunk("Q1")

        var refusal: Throwable? = null
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = {},
            onRefusal = { refusal = it },
        )

        // No token, then the future completes: the probe finds it dead.
        listener!!.run(null, true)
        nextFuture.set("")

        assertTrue("expected a refusal, got $refusal", refusal is ContextOverflowException)
        verify(live).close()
        // The clone is the session now, so the next input goes to it.
        session.addQueryChunk("Q2")
        verify(snapshot).addQueryChunk("Q2")
    }

    @Test
    fun `a synchronous OUT_OF_RANGE is the same refusal`() {
        clones.addLast { snapshot }
        generateThrows = IllegalStateException(
            "Input is too long for the model to process: current_step(449) " +
                "+ input_size(94) was not less than maxTokens(512)",
        )
        val session = session()
        session.addQueryChunk("Q1")

        var refusal: Throwable? = null
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = {},
            onRefusal = { refusal = it },
        )

        assertTrue("expected a refusal, got $refusal", refusal is ContextOverflowException)
        verify(live).close()
    }

    @Test
    fun `a refusal in a later turn goes back to the clone taken before that turn`() {
        // A clone before each turn. The refusal in the second turn has to
        // restore to the second one: the first carries none of the first turn's
        // conversation, so restoring it throws the whole history away, which is
        // what a real session did before this was fixed.
        val beforeFirstTurn: LlmInferenceSession = mock(LlmInferenceSession::class.java)
        val beforeSecondTurn: LlmInferenceSession = mock(LlmInferenceSession::class.java)
        clones.addLast { beforeFirstTurn }
        clones.addLast { beforeSecondTurn }
        val session = session()

        session.addQueryChunk("My name is Alice.")
        var refusal: Throwable? = null
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = {},
            onRefusal = { refusal = it },
        )
        listener!!.run("Hello Alice", true)
        nextFuture.set("Hello Alice")
        assertEquals(null, refusal)

        // The next turn does not fit, and MediaPipe refuses it in the call.
        generateThrows = IllegalStateException(
            "Input is too long for the model to process: current_step(48) " +
                "+ input_size(625) was not less than maxTokens(512)",
        )
        session.addQueryChunk("Q2")
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = {},
            onRefusal = { refusal = it },
        )

        assertTrue("expected a refusal, got $refusal", refusal is ContextOverflowException)
        verify(live).close()
        // The next input goes to the clone taken before the refused turn, which
        // is the session the first turn left, not the empty one.
        session.addQueryChunk("What is my name?")
        verify(beforeSecondTurn).addQueryChunk("What is my name?")
        verify(beforeFirstTurn, never()).addQueryChunk("What is my name?")
        // One clone per turn: the bug was that the second turn reused the first
        // turn's clone and never took its own.
        verify(live, times(2)).cloneSession()
    }

    @Test
    fun `a turn that wrote text leaves the session as it is`() {
        clones.addLast { snapshot }
        val session = session()
        session.addQueryChunk("Q1")

        var refusal: Throwable? = null
        session.generateResponseAsyncTagged(
            onResult = { _, _ -> },
            onSettled = {},
            onRefusal = { refusal = it },
        )
        listener!!.run("Hello", true)
        nextFuture.set("Hello")

        assertEquals(null, refusal)
        verify(live, never()).close()
        // Only the snapshot clone: no probe, because the turn wrote text.
        verify(live, times(1)).cloneSession()
    }
}
