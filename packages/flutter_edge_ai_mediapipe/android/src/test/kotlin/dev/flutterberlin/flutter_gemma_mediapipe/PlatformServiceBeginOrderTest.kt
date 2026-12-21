package dev.flutterberlin.flutter_gemma_mediapipe

import android.content.Context
import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.MediaPipeSession
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.SessionGate
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import org.junit.Assert.assertEquals
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.stubbing.Answer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executor
import kotlin.coroutines.CoroutineContext

/**
 * Dart sends a stop right after the start; both handlers queue their work on
 * the IO pool, which may run the stop first. The start's handler begins the
 * generation before it queues, so the stop is held for it, not dropped as idle.
 */
class PlatformServiceBeginOrderTest {

    private class Queue : CoroutineDispatcher() {
        val tasks = CopyOnWriteArrayList<Runnable>()
        override fun dispatch(context: CoroutineContext, block: Runnable) {
            tasks.add(block)
        }
    }

    /** A MediaPipe session that logs its calls; a clone shares the log. */
    private class Fake(val calls: CopyOnWriteArrayList<String> = CopyOnWriteArrayList()) {
        @Volatile var listener: ProgressListener<String>? = null
        val future: SettableFuture<String> = SettableFuture.create()
        val clones = CopyOnWriteArrayList<Fake>()
        val mock: LlmInferenceSession = mock(LlmInferenceSession::class.java, Answer { inv ->
            when (inv.method.name) {
                "generateResponseAsync" -> {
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

        fun generating(): Fake? = (listOf(this) + clones).firstOrNull { it.listener != null }
    }

    private class Setup(sessionId: Long?) {
        val queue = Queue()
        val root = Fake()
        val service = PlatformServiceImpl(
            mock(Context::class.java), CoroutineScope(queue + SupervisorJob()), queue,
        )
        init {
            val s = MediaPipeSession(
                SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
                root.mock, SessionGate(), 120_000L, Executor { it.run() },
            )
            s.addQueryChunk("q")
            service.putSessionForTest(sessionId, s)
        }

        fun cancels() = root.calls.count { it == "cancel" }
    }

    private fun waitFor(done: () -> Boolean) {
        val end = System.nanoTime() + 10_000_000_000L
        while (!done() && System.nanoTime() < end) Thread.sleep(5)
    }

    /** Runs the stop's queued work before the start's: [askStart] is queued
     *  first, [askStop] second. A blocking start runs on its own thread. */
    private fun stopRunsFirst(t: Setup, blocking: Boolean, askStart: () -> Unit, askStop: () -> Unit) {
        askStart()
        askStop()
        assertEquals(2, t.queue.tasks.size)
        val (startWork, stopWork) = t.queue.tasks.toList()
        t.queue.tasks.clear()
        stopWork.run()
        val runner = if (blocking) Thread { startWork.run() }.also { it.start() } else null
        if (!blocking) startWork.run()
        waitFor { t.root.generating() != null }
        val on = t.root.generating()!!
        assertEquals("sent before the first text", 0, t.cancels())
        on.listener!!.run("Hel", false)
        assertEquals("the stop was dropped as idle", 1, t.cancels())
        on.future.set("Hel")
        on.listener!!.run("", true)
        runner?.join(10_000)
    }

    @Test(timeout = 30_000)
    fun aStopRightAfterAStreamedSessionStartIsHeld() {
        val t = Setup(1L)
        stopRunsFirst(t, blocking = false,
            { t.service.generateResponseAsyncForSession(1L) {} },
            { t.service.stopGenerationForSession(1L) {} })
    }

    @Test(timeout = 30_000)
    fun aStopRightAfterABlockingSessionStartIsHeld() {
        val t = Setup(1L)
        stopRunsFirst(t, blocking = true,
            { t.service.generateResponseForSession(1L) {} },
            { t.service.stopGenerationForSession(1L) {} })
    }

    @Test(timeout = 30_000)
    fun aStopRightAfterAStreamedStartIsHeld() {
        val t = Setup(null)
        stopRunsFirst(t, blocking = false,
            { t.service.generateResponseAsync {} },
            { t.service.stopGeneration {} })
    }

    @Test(timeout = 30_000)
    fun aStopRightAfterABlockingStartIsHeld() {
        val t = Setup(null)
        stopRunsFirst(t, blocking = true,
            { t.service.generateResponse {} },
            { t.service.stopGeneration {} })
    }

    @Test(timeout = 30_000)
    fun aStartWhoseWorkNeverRunsLeavesNoGenerationBegun() {
        val t = Setup(1L)
        val job = SupervisorJob()
        val service = PlatformServiceImpl(
            mock(Context::class.java), CoroutineScope(t.queue + job), t.queue,
        )
        val s = MediaPipeSession(
            SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
            t.root.mock, SessionGate(), 120_000L, Executor { it.run() },
        )
        service.putSessionForTest(2L, s)
        service.generateResponseAsyncForSession(2L) {}
        job.cancel() // cleanup(): the queued work will not run
        t.queue.tasks.toList().forEach { it.run() }
        t.queue.tasks.clear()
        assertEquals("the work never ran, yet its generation stays begun", false, s.generationRunning())
    }

    @Test(timeout = 30_000)
    fun aStartThatFailsBeforeTakingItLeavesNoGenerationBegun() {
        val t = Setup(1L)
        val s = MediaPipeSession(
            SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
            t.root.mock, SessionGate(), 120_000L, Executor { it.run() },
        )
        t.service.putSessionForTest(3L, s)
        t.service.generateResponseAsyncForSession(3L) {}
        assertEquals(true, s.generationRunning())
        t.service.closeModel {} // the session is gone before the work runs
        t.queue.tasks.toList().forEach { it.run() }
        assertEquals("a failed start kept its generation begun", false, s.generationRunning())
    }
}
