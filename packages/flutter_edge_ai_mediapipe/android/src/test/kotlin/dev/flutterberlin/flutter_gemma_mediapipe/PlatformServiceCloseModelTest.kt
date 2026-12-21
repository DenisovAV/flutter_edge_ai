package dev.flutterberlin.flutter_gemma_mediapipe

import android.content.Context
import dev.flutterberlin.flutter_gemma_mediapipe.engines.EngineCapabilities
import dev.flutterberlin.flutter_gemma_mediapipe.engines.EngineConfig
import dev.flutterberlin.flutter_gemma_mediapipe.engines.InferenceEngine
import dev.flutterberlin.flutter_gemma_mediapipe.engines.InferenceSession
import dev.flutterberlin.flutter_gemma_mediapipe.engines.SessionConfig
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.junit.Assert.assertEquals
import org.junit.Test
import org.mockito.Mockito.mock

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

    private inner class FakeEngine : InferenceEngine {
        override val isInitialized = true
        override val capabilities = EngineCapabilities()
        override suspend fun initialize(config: EngineConfig) = Unit
        override fun createSession(config: SessionConfig): InferenceSession {
            block()
            log.add("created")
            return FakeSession()
        }
        override fun close() { log.add("engine closed") }
    }

    private val service = PlatformServiceImpl(
        mock(Context::class.java), CoroutineScope(Dispatchers.IO + SupervisorJob()), Dispatchers.Unconfined,
    ).also { it.putEngineForTest(FakeEngine()) }

    private fun closeModel() = service.closeModel {
        log.add("model closed")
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
}
