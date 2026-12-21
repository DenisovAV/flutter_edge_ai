package dev.flutterberlin.flutter_gemma_mediapipe

import android.content.Context
import com.google.common.util.concurrent.SettableFuture
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import com.google.mediapipe.tasks.genai.llminference.ProgressListener
import dev.flutterberlin.flutter_gemma_mediapipe.engines.EngineCapabilities
import dev.flutterberlin.flutter_gemma_mediapipe.engines.EngineConfig
import dev.flutterberlin.flutter_gemma_mediapipe.engines.InferenceEngine
import dev.flutterberlin.flutter_gemma_mediapipe.engines.InferenceSession
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.MediaPipeSession
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.SessionGate
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.junit.Assert.assertEquals
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.stubbing.Answer

/**
 * Dart builds the next model once `closeModel` has replied, so the reply waits
 * for the engine, and the engine for what still runs on it.
 */
class PlatformServiceCloseModelTest {

    private val log = CopyOnWriteArrayList<String>()
    private val entered = CountDownLatch(1)
    private val release = CountDownLatch(1)
    private val replied = CountDownLatch(2)

    private fun block() {
        entered.countDown()
        release.await()
    }

    private inner class FakeSession : InferenceSession {
        override fun addQueryChunk(prompt: String) = Unit
        override fun addImage(imageBytes: ByteArray) = Unit
        override fun addAudio(audioBytes: ByteArray) = Unit
        override fun generateResponse(): String { block(); log.add("generated"); return "" }
        override fun sizeInTokens(prompt: String): Int = 0
        override fun cancelGeneration() { log.add("cancel") }
        override fun close() { log.add("session closed") }
    }

    private var creationFails = false
    private var closeFails = false

    private inner class FakeEngine : InferenceEngine {
        override val isInitialized = true
        override val capabilities = EngineCapabilities()
        override suspend fun initialize(config: EngineConfig) = block()
        override fun createSession(config: SessionConfig): InferenceSession {
            block()
            check(!creationFails) { "no session" }
            log.add("created")
            return FakeSession()
        }
        override fun close() {
            log.add("engine closed")
            check(!closeFails) { "engine stuck" }
        }
    }

    private val service = PlatformServiceImpl(
        mock(Context::class.java), CoroutineScope(Dispatchers.IO + SupervisorJob()), Dispatchers.Unconfined,
        createEngine = { _, _ -> FakeEngine() },
    ).also { it.putEngineForTest(FakeEngine()) }

    private fun closeModel() = service.closeModel {
        log.add(it.exceptionOrNull()?.message ?: "model closed")
        replied.countDown()
    }

    @Test(timeout = 30_000)
    fun aModelClosedWhileASessionIsCreatedGoesAfterThatSession() {
        service.createSessionForId(1L, 1.0, 1L, 1L, null, null, null, null, null, null) {
            log.add(if (it.isFailure) "refused" else "opened")
            replied.countDown()
        }
        entered.await()
        closeModel()
        assertEquals(emptyList<String>(), log)
        release.countDown()
        replied.await()
        assertEquals(
            listOf("created", "session closed", "engine closed", "model closed"),
            log - "refused",
        )
        assertEquals(1, log.count { it == "refused" })
    }

    @Test(timeout = 30_000)
    fun aModelClosedWhileAReplyIsGeneratedGoesAfterIt() {
        service.putSessionForTest(1L, FakeSession())
        service.generateResponseForSession(1L) { replied.countDown() }
        entered.await()
        closeModel()
        assertEquals(listOf("cancel"), log)
        release.countDown()
        replied.await()
        assertEquals(
            listOf("cancel", "generated", "session closed", "engine closed", "model closed"),
            log,
        )
    }

    @Test(timeout = 30_000)
    fun aModelClosedWhileAReplyStreamsGoesAfterIt() =
        closedWhileStreaming(1L) { service.generateResponseAsyncForSession(1L, it) }

    @Test(timeout = 30_000)
    fun aModelClosedWhileTheSingleSessionStreamsGoesAfterIt() =
        closedWhileStreaming(null) { service.generateResponseAsync(it) }

    private fun closedWhileStreaming(id: Long?, start: ((Result<Unit>) -> Unit) -> Unit) {
        lateinit var listener: ProgressListener<String>
        val future = SettableFuture.create<String>()
        val native = mock(LlmInferenceSession::class.java, Answer { inv ->
            when (inv.method.name) {
                "generateResponseAsync" -> {
                    @Suppress("UNCHECKED_CAST")
                    listener = inv.arguments[0] as ProgressListener<String>
                    entered.countDown()
                    future
                }
                "cloneSession" -> mock(LlmInferenceSession::class.java)
                else -> null
            }
        })
        service.putSessionForTest(id, MediaPipeSession(SessionConfig(), native, SessionGate(), 120_000L))
        start { replied.countDown() }
        entered.await()
        closeModel()
        Thread.sleep(200)
        assertEquals(emptyList<String>(), log)
        future.set("")
        listener.run("", true)
        replied.await()
        assertEquals(listOf("engine closed", "model closed"), log)
    }

    @Test(timeout = 30_000)
    fun aModelClosedWhileASessionFailsToBeCreatedStillCloses() {
        creationFails = true
        service.createSessionForId(1L, 1.0, 1L, 1L, null, null, null, null, null, null) {
            assertEquals("no session", it.exceptionOrNull()?.message)
            replied.countDown()
        }
        entered.await()
        closeModel()
        assertEquals(emptyList<String>(), log)
        release.countDown()
        replied.await()
        assertEquals(listOf("engine closed", "model closed"), log)
    }

    @Test(timeout = 30_000)
    fun aModelWhoseEngineFailsToCloseSaysSo() {
        closeFails = true
        replied.countDown()
        closeModel()
        replied.await()
        assertEquals(listOf("engine closed", "engine stuck"), log)
    }

    @Test(timeout = 30_000)
    fun aModelLoadedAfterTheDetachIsClosed() {
        service.createModel(1L, "m.task", null, null, null, null) {
            log.add(if (it.isFailure) "refused" else "loaded")
            replied.countDown()
        }
        entered.await()
        service.cleanup() // closes the engine that was open
        assertEquals(listOf("engine closed"), log)
        release.countDown()
        replied.countDown()
        replied.await()
        assertEquals(listOf("engine closed", "engine closed", "refused"), log)
    }
}
