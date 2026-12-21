package dev.flutterberlin.flutter_gemma_mediapipe.engines

import java.util.concurrent.Executor

/**
 * Holds back releasing sessions and engines while a generation runs or a
 * session is being created, and releases them once neither does.
 *
 * MediaPipe (tasks-genai 0.10.33) cannot release anything mid-generation:
 * - a session's `close()` throws "Previous invocation still processing" while
 *   an async response is pending. The lock it checks belongs to the engine,
 *   so this holds for every session of that engine;
 * - a session closed during a synchronous `generateResponse()` passes that
 *   check and is deleted under the running native call;
 * - an engine's `close()` deletes it without checking at all.
 *
 * Teardown can come at any of those moments (#590: the activity destroyed
 * mid-response), so every release goes through [retire]. A release that is
 * held back happens when the last generation ends; one that cannot happen
 * because the generation never ends leaks, which beats a native crash.
 */
internal class ReleaseGate(
  private val releaseExecutor: Executor,
  private val warn: (String) -> Unit,
) {
  private val lock = Any()
  private var running = 0
  private val sessions = mutableListOf<InferenceSession>()
  private val engines = mutableListOf<InferenceEngine>()
  private val waiting = mutableListOf<(Throwable?) -> Unit>()

  /** A generation or a session's creation is starting; [end] must follow
   *  exactly once. */
  fun begin() {
    synchronized(lock) { running++ }
  }

  /**
   * What [begin] announced is over. MediaPipe reports that on its callback thread, so a
   * release this allows runs on [releaseExecutor], never inside the callback
   * of the session it deletes.
   */
  fun end() {
    val pending = synchronized(lock) {
      if (running > 0) running--
      running == 0 && (sessions.isNotEmpty() || engines.isNotEmpty() || waiting.isNotEmpty())
    }
    if (pending) releaseExecutor.execute { releaseIfIdle() }
  }

  /** Releases [session] and [engine] now if nothing is generating, else later. */
  fun retire(session: InferenceSession? = null, engine: InferenceEngine? = null) =
    retire(listOfNotNull(session), engine, null)

  /**
   * The same for several sessions. [onReleased] runs once, on
   * [releaseExecutor], when they are released and the engine has freed what its
   * close left behind; it gets the first failure, or null.
   */
  fun retire(
    sessions: List<InferenceSession>,
    engine: InferenceEngine?,
    onReleased: ((Throwable?) -> Unit)?,
  ) {
    synchronized(lock) {
      this.sessions += sessions
      engine?.let(engines::add)
      onReleased?.let(waiting::add)
    }
    releaseIfIdle()
  }

  private fun releaseIfIdle() {
    // Under the lock, so no generation can begin in the middle of it.
    synchronized(lock) {
      if (running > 0) return
      var failure: Throwable? = null
      fun attempt(what: String, release: () -> Unit) {
        runCatching(release).onFailure {
          warn("$what close failed: ${it.message}")
          failure = failure ?: it
        }
      }
      // Sessions before the engines they belong to.
      sessions.forEach { attempt("Session", it::close) }
      sessions.clear()
      engines.forEach { attempt("Engine", it::close) }
      val closed = engines.toList()
      engines.clear()
      if (waiting.isEmpty()) return
      val waiters = waiting.toList()
      waiting.clear()
      // Not here: this can be the main thread, and awaitClosed blocks.
      releaseExecutor.execute {
        closed.forEach { attempt("Engine", it::awaitClosed) }
        waiters.forEach { it(failure) }
      }
    }
  }
}
