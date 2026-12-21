package dev.flutterberlin.flutter_gemma_mediapipe

import android.content.Context
import android.util.Log

import io.flutter.plugin.common.EventChannel
import java.util.concurrent.Executors
import kotlinx.coroutines.*

import dev.flutterberlin.flutter_gemma_mediapipe.engines.*
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.ContextOverflowException
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.Begun
import dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe.MediaPipeSession

internal class PlatformServiceImpl internal constructor(
  val context: Context,
  /** Runs every call's work; only a test passes its own. */
  private val scope: CoroutineScope,
  /** Where events reach Flutter; only a test passes its own. */
  private val main: CoroutineDispatcher,
  /** Makes a model's engine; only a test passes its own. */
  private val createEngine: (String, Context) -> InferenceEngine = EngineFactory::createFromModelPath,
) : PlatformService, EventChannel.StreamHandler {
  constructor(context: Context) :
    this(context, CoroutineScope(Dispatchers.IO + SupervisorJob()), Dispatchers.Main)

  companion object {
    private const val TAG = "FlutterEdgeAiMediaPipePlugin"

    // Process-wide: a release held back by one engine instance may come due
    // after that instance (and its coroutine scope) is gone.
    private val RELEASES = Executors.newSingleThreadExecutor { task ->
      Thread(task, "flutter_edge_ai_mediapipe-release").apply { isDaemon = true }
    }
  }

  // Every session and engine is released through this, never closed directly:
  // MediaPipe throws or crashes when one is released mid-generation (#590).
  private val gate = ReleaseGate(RELEASES) { Log.w(TAG, it) }
  private var eventSink: EventChannel.EventSink? = null
  private val engineLock = Any()  // Lock for thread-safe engine access

  @Volatile private var engine: InferenceEngine? = null
  @Volatile private var session: InferenceSession? = null

  // Multi-session (.task): concurrently-open sessions keyed by sessionId.
  // The singleton `session` above stays the legacy path; these are the
  // openSession() sessions. Generation is serialized in Dart (a Mutex), so
  // at most one of these streams at a time — the shared event channel stays
  // unambiguous.
  private val sessionMap = mutableMapOf<Long, InferenceSession>()
  private val sessionMapLock = Any()

  // RAG components
  // 0.15.2: embedding implementation moved to Dart (LitertEmbeddingModel
  // via dart:ffi). The pigeon contract below is kept for ABI continuity
  // but the Dart side never calls into it.

  // Runs inside FlutterEngine.destroy(), possibly while a response is still
  // generating. Nothing here may throw, or the engine teardown stops short and
  // the exception escapes Activity.onDestroy (#590). Generation is cancelled;
  // the gate releases the sessions and the engine once it has stopped.
  fun cleanup() {
    scope.cancel()
    synchronized(engineLock) {
      val sessions = synchronized(sessionMapLock) {
        sessionMap.values.toList().also { sessionMap.clear() }
      }
      for (s in listOfNotNull(session) + sessions) {
        s.cancelGeneration()
        gate.retire(session = s)
      }
      gate.retire(engine = engine)
      session = null
      engine = null
    }
    // 0.15.2: embedding lifetime managed by Dart (LitertEmbeddingModel).
  }

  override fun createModel(
    maxTokens: Long,
    modelPath: String,
    loraRanks: List<Long>?,
    preferredBackend: PreferredBackend?,
    maxNumImages: Long?,
    supportAudio: Boolean?,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        // Build configuration first (before touching state)
        val config = EngineConfig(
          modelPath = modelPath,
          maxTokens = maxTokens.toInt(),
          supportedLoraRanks = loraRanks?.map { it.toInt() },
          preferredBackend = preferredBackend,
          maxNumImages = maxNumImages?.toInt(),
          supportAudio = supportAudio,
        )

        // Create and initialize new engine BEFORE clearing old state
        // This ensures we don't leave state inconsistent on failure
        val newEngine = createEngine(modelPath, context)
        newEngine.initialize(config)

        // Only now clear old state and swap in new engine (thread-safe)
        synchronized(engineLock) {
          // cleanup() cancels the scope first: it ran, or it waits for this lock.
          if (!isActive) {
            gate.retire(engine = newEngine)
            throw CancellationException("Detached while the model was loading")
          }
          session?.cancelGeneration()
          gate.retire(session = session, engine = engine)
          session = null
          engine = newEngine
        }

        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun closeModel(callback: (Result<Unit>) -> Unit) {
    synchronized(engineLock) {
      val sessions = listOfNotNull(session) + synchronized(sessionMapLock) {
        sessionMap.values.toList().also { sessionMap.clear() }
      }
      sessions.forEach { it.cancelGeneration() }
      // Replies only when the engine is gone: Dart builds the next model on
      // this reply, and two models must not be in memory at once.
      gate.retire(sessions, engine) { error ->
        callback(if (error == null) Result.success(Unit) else Result.failure(error))
      }
      session = null
      engine = null
    }
  }

  override fun createSession(
    temperature: Double,
    randomSeed: Long,
    topK: Long,
    topP: Double?,
    loraPath: String?,
    enableVisionModality: Boolean?,
    enableAudioModality: Boolean?,
    systemInstruction: String?,
    enableThinking: Boolean?,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        synchronized(engineLock) {
          val currentEngine = engine
            ?: throw IllegalStateException("Inference model is not created")

          val config = SessionConfig(
            temperature = temperature.toFloat(),
            randomSeed = randomSeed.toInt(),
            topK = topK.toInt(),
            topP = topP?.toFloat(),
            loraPath = loraPath,
            enableVisionModality = enableVisionModality,
            enableAudioModality = enableAudioModality,
            systemInstruction = systemInstruction,
            enableThinking = enableThinking ?: false,
          )

          gate.retire(session = session)
          session = currentEngine.createSession(config)
        }
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun closeSession(callback: (Result<Unit>) -> Unit) {
    synchronized(engineLock) {
      try {
        gate.retire(session = session)
        session = null
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun sizeInTokens(prompt: String, callback: (Result<Long>) -> Unit) {
    scope.launch {
      try {
        val currentSession = session
          ?: throw IllegalStateException("Session not created")
        val size = currentSession.sizeInTokens(prompt)
        callback(Result.success(size.toLong()))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun addQueryChunk(prompt: String, callback: (Result<Unit>) -> Unit) {
    scope.launch {
      try {
        val currentSession = session
          ?: throw IllegalStateException("Session not created")
        currentSession.addQueryChunk(prompt)
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun addImage(imageBytes: ByteArray, callback: (Result<Unit>) -> Unit) {
    scope.launch {
      try {
        val currentSession = session
          ?: throw IllegalStateException("Session not created")
        currentSession.addImage(imageBytes)
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun addAudio(audioBytes: ByteArray, callback: (Result<Unit>) -> Unit) {
    scope.launch {
      try {
        session?.addAudio(audioBytes) ?: throw IllegalStateException("Session not created")
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun generateResponse(callback: (Result<String>) -> Unit) {
    val begun = Begun.on(session)
    launchOwning(begun) {
      try {
        val currentSession = session
          ?: throw IllegalStateException("Session not created")
        val generation = begun.takeFor(currentSession)
        gate.begin()
        val result = try {
          if (currentSession is MediaPipeSession) {
            currentSession.generateResponse(generation)
          } else {
            currentSession.generateResponse()
          }
        } finally {
          gate.end()
        }
        callback(Result.success(result))
      } catch (e: Exception) {
        callback(Result.failure(asTurnError(e)))
      }
    }
  }

  override fun generateResponseAsync(callback: (Result<Unit>) -> Unit) {
    val begun = Begun.on(session)
    launchOwning(begun) {
      try {
        val s = session as? MediaPipeSession
          ?: throw IllegalStateException("Session not created")
        val generation = begun.takeFor(s)
        gate.begin()
        s.generateResponseAsync(
          generation,
          onResult = { result, done ->
            emit(null, s) {
              it.success(mapOf("partialResult" to result, "done" to done))
              if (done) it.endOfStream()
            }
          },
          onSettled = gate::end,
          onRefusal = { error -> emit(null, s) { it.error(codeOf(error), error.message, null) } },
        )
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun stopGeneration(callback: (Result<Unit>) -> Unit) {
    scope.launch {
      try {
        val currentSession = session
          ?: throw IllegalStateException("Session not created")
        currentSession.cancelGeneration()
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  // === Multi-session (.task) — session-scoped twins keyed by sessionId. ===
  // The legacy singleton methods above are untouched; these address one of N
  // concurrently-open sessions held in [sessionMap].

  /**
   * Runs [block] on [scope] with [begun] in its care: a job that ends without
   * taking it (it failed, or never ran because [scope] was cancelled) gives
   * the generation back.
   */
  private fun launchOwning(begun: Begun, block: suspend CoroutineScope.() -> Unit) {
    scope.launch(block = block).invokeOnCompletion { begun.abandon() }
  }

  /** Puts [s] where [sessionId] (null: the single-session lane) finds it.
   *  Only a test calls this. */
  internal fun putSessionForTest(sessionId: Long?, s: InferenceSession) {
    if (sessionId == null) {
      session = s
    } else {
      synchronized(sessionMapLock) { sessionMap[sessionId] = s }
    }
  }

  /** Makes [e] the open model's engine. Only a test calls this. */
  internal fun putEngineForTest(e: InferenceEngine) {
    engine = e
  }

  /** The session [sessionId] names now, or null; never throws. */
  private fun findSession(sessionId: Long): InferenceSession? =
    synchronized(sessionMapLock) { sessionMap[sessionId] }

  private fun requireSession(sessionId: Long): InferenceSession =
    synchronized(sessionMapLock) {
      sessionMap[sessionId]
        ?: throw IllegalStateException("Session $sessionId not found")
    }

  override fun createSessionForId(
    sessionId: Long,
    temperature: Double,
    randomSeed: Long,
    topK: Long,
    topP: Double?,
    loraPath: String?,
    enableVisionModality: Boolean?,
    enableAudioModality: Boolean?,
    systemInstruction: String?,
    enableThinking: Boolean?,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        val config = SessionConfig(
          temperature = temperature.toFloat(),
          randomSeed = randomSeed.toInt(),
          topK = topK.toInt(),
          topP = topP?.toFloat(),
          loraPath = loraPath,
          enableVisionModality = enableVisionModality,
          enableAudioModality = enableAudioModality,
          systemInstruction = systemInstruction,
          enableThinking = enableThinking ?: false,
        )
        // Built OUTSIDE the locks, as createSession can be slow; the gate keeps
        // the engine until it has returned, also when the model closes meanwhile.
        val currentEngine = synchronized(engineLock) {
          val open = engine ?: throw IllegalStateException("Inference model is not created")
          gate.begin()
          open
        }
        try {
          val newSession = currentEngine.createSession(config)
          synchronized(engineLock) {
            if (engine !== currentEngine) {
              gate.retire(session = newSession)
              throw IllegalStateException("The model was closed while its session was created")
            }
            synchronized(sessionMapLock) {
              sessionMap[sessionId]?.let { gate.retire(session = it) }
              sessionMap[sessionId] = newSession
            }
          }
        } finally {
          gate.end()
        }
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun closeSessionId(sessionId: Long, callback: (Result<Unit>) -> Unit) {
    try {
      synchronized(sessionMapLock) {
        sessionMap.remove(sessionId)?.let { gate.retire(session = it) }
      }
      callback(Result.success(Unit))
    } catch (e: Exception) {
      callback(Result.failure(e))
    }
  }

  override fun sizeInTokensForSession(
    sessionId: Long,
    prompt: String,
    callback: (Result<Long>) -> Unit
  ) {
    scope.launch {
      try {
        callback(Result.success(requireSession(sessionId).sizeInTokens(prompt).toLong()))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun addQueryChunkToSession(
    sessionId: Long,
    prompt: String,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        requireSession(sessionId).addQueryChunk(prompt)
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun addImageToSession(
    sessionId: Long,
    imageBytes: ByteArray,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        requireSession(sessionId).addImage(imageBytes)
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun addAudioToSession(
    sessionId: Long,
    audioBytes: ByteArray,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        requireSession(sessionId).addAudio(audioBytes)
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun generateResponseForSession(
    sessionId: Long,
    callback: (Result<String>) -> Unit
  ) {
    val begun = Begun.on(findSession(sessionId))
    launchOwning(begun) {
      try {
        val s = requireSession(sessionId)
        val generation = begun.takeFor(s)
        gate.begin()
        val result = try {
          if (s is MediaPipeSession) s.generateResponse(generation) else s.generateResponse()
        } finally {
          gate.end()
        }
        callback(Result.success(result))
      } catch (e: Exception) {
        callback(Result.failure(asTurnError(e)))
      }
    }
  }

  override fun generateResponseAsyncForSession(
    sessionId: Long,
    callback: (Result<Unit>) -> Unit
  ) {
    val begun = Begun.on(findSession(sessionId))
    launchOwning(begun) {
      try {
        val s = requireSession(sessionId)
        val mpSession = s as? MediaPipeSession
          ?: throw IllegalStateException(
            "Session $sessionId does not support tagged async streaming")
        val generation = begun.takeFor(mpSession)
        // Tag every chunk with sessionId and push over the shared event
        // channel directly (NOT via endOfStream — that would close the channel
        // for other sessions). Dart demuxes by the sessionId key.
        try {
          gate.begin()
          mpSession.generateResponseAsync(
            generation,
            onResult = { result, done ->
              val payload = mapOf(
                "partialResult" to result,
                "done" to done,
                "sessionId" to sessionId,
              )
              emit(sessionId, mpSession) { it.success(payload) }
            },
            onSettled = gate::end,
            onRefusal = { refusal -> emitSessionError(sessionId, mpSession, refusal) },
          )
        } catch (e: Exception) {
          emitSessionError(sessionId, mpSession, e)
        }
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  /** The code Dart turns into a ContextLimitException, or ERROR. */
  private fun codeOf(error: Throwable): String =
    if (error is ContextOverflowException) "CONTEXT_LIMIT" else "ERROR"

  /**
   * A turn the context window refused reaches Dart as the one code the Dart
   * side turns into a ContextLimitException. Pigeon passes a [FlutterError]
   * through with its own code and every other exception as its class name, so
   * a refusal returned through `Result.failure` needs the code spelled out or
   * it arrives as `ContextOverflowException`, which Dart does not know.
   */
  private fun asTurnError(e: Exception): Exception =
    if (e is ContextOverflowException) {
      FlutterError("CONTEXT_LIMIT", e.message, null)
    } else {
      e
    }

  /**
   * Reports a generation-time error to Dart as a TAGGED DATA event, not an
   * EventChannel error: the latter would reach every session's listener and
   * lose the sessionId. A refused input carries its own code, so Dart can end
   * the turn as a context limit instead of as a plain failure.
   */
  private fun emitSessionError(sessionId: Long, from: InferenceSession, error: Throwable) {
    val payload = mapOf(
      "code" to codeOf(error),
      "message" to (error.message ?: "generation failed"),
      "sessionId" to sessionId,
    )
    emit(sessionId, from) { it.success(payload) }
  }

  /**
   * Runs [send] on the main thread for an event of [from]'s turn, unless
   * [sessionId] (null: the single-session lane) names another session by then:
   * Dart rebuilds a session in the same place, and the end of the old one's turn
   * is sent after the engine is idle, when the next turn may listen.
   */
  private fun emit(
    sessionId: Long?,
    from: InferenceSession,
    send: (EventChannel.EventSink) -> Unit,
  ) {
    scope.launch(main) {
      val current = if (sessionId == null) session else findSession(sessionId)
      if (current === from) eventSink?.let(send)
    }
  }

  override fun stopGenerationForSession(
    sessionId: Long,
    callback: (Result<Unit>) -> Unit
  ) {
    scope.launch {
      try {
        requireSession(sessionId).cancelGeneration()
        callback(Result.success(Unit))
      } catch (e: Exception) {
        callback(Result.failure(e))
      }
    }
  }

  override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
    eventSink = events
  }

  override fun onCancel(arguments: Any?) {
    eventSink = null
  }

  // 0.15.2: embedding pigeon methods dropped from PlatformService contract.
  // Dart now talks to LiteRT C API directly via dart:ffi
  // (flutter_edge_ai_litertlm's lib/src/embedding/litert_embedding_pass.dart).
}
