package dev.flutterberlin.flutter_gemma_mediapipe

import android.content.Context
import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.FlowFactory
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.MediaPipeSession
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.SessionGate
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.junit.Assert.assertEquals
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.stubbing.Answer

/**
 * Dart rebuilds a session under the same id. The old session's turn ends after
 * that, and its events must not reach the turn of the session that took the id.
 */
class PlatformServiceSessionEventsTest {

    private class Fake {
        var listener: ProgressListener<String>? = null
        val future: SettableFuture<String> = SettableFuture.create()
        val mock: LlmInferenceSession = mock(LlmInferenceSession::class.java, Answer { inv ->
            when (inv.method.name) {
                "generateResponseAsync" -> {
                    @Suppress("UNCHECKED_CAST")
                    listener = inv.arguments[0] as ProgressListener<String>
                    future
                }
                "cloneSession" -> mock(LlmInferenceSession::class.java)
                else -> null
            }
        })
    }

    private val events = CopyOnWriteArrayList<Map<*, *>>()
    private val gates = mutableListOf<SessionGate>()
    private val service = PlatformServiceImpl(
        mock(Context::class.java),
        CoroutineScope(Dispatchers.Unconfined + SupervisorJob()),
        Dispatchers.Unconfined,
    ).also {
        it.onListen(null, object : EventChannel.EventSink {
            override fun success(event: Any?) { events.add(event as Map<*, *>) }
            override fun error(code: String?, message: String?, details: Any?) {}
            override fun endOfStream() {}
        })
    }

    private fun open(id: Long): Fake {
        val fake = Fake()
        val gate = SessionGate().also { gates.add(it) }
        service.putSessionForTest(
            id,
            MediaPipeSession(
                SessionConfig(), FlowFactory.createSharedFlow(), FlowFactory.createSharedFlow(),
                fake.mock, gate, 120_000L,
            ),
        )
        return fake
    }

    /** Lets the work after a turn, queued on the engines' workers, run. */
    private fun settle() = gates.forEach { it.worker.submit {}.get(10, TimeUnit.SECONDS) }

    private fun texts() = events.map { it["partialResult"] ?: it["code"] }

    @Test(timeout = 30_000)
    fun aReplacedSessionsTextAndEndAreDropped() {
        val old = open(1L)
        service.generateResponseAsyncForSession(1L) {}
        old.listener!!.run("a", false)
        service.closeSessionId(1L) {}
        old.listener!!.run("b", false)
        val new = open(1L)
        service.generateResponseAsyncForSession(1L) {}
        old.listener!!.run("c", false)
        old.future.set("abc")
        old.listener!!.run("", true) // held back, sent by the worker
        settle()
        new.listener!!.run("n", false)
        assertEquals(listOf("a", "n"), texts())
        new.future.set("n")
        new.listener!!.run("", true)
        settle()
        assertEquals(listOf("a", "n", ""), texts())
        assertEquals(true, events.last()["done"])
    }

    @Test(timeout = 30_000)
    fun aReplacedSessionsErrorIsDropped() {
        val old = open(1L)
        service.generateResponseAsyncForSession(1L) {}
        service.closeSessionId(1L) {}
        val new = open(1L)
        service.generateResponseAsyncForSession(1L) {}
        old.future.setException(IllegalStateException("old"))
        settle()
        assertEquals(emptyList<Any?>(), texts())
        new.future.setException(IllegalStateException("new"))
        settle()
        assertEquals(listOf("ERROR"), texts())
        assertEquals("new", events.single()["message"])
    }
}
