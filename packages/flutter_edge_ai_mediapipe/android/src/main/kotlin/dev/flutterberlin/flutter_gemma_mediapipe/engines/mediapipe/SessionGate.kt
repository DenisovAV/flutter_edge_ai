package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import android.util.Log
import com.google.mediapipe.tasks.genai.llminference.LlmInferenceSession
import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * The engine-wide coordination that keeps MediaPipe's own threads out of the
 * work that must not run there (#882).
 *
 * `cloneSession()` and `close()` must never run inside a MediaPipe callback:
 * the callback holds the engine's invocation lock, so a clone taken there
 * never returns, on a healthy session too. They also fail while any session of
 * the same engine is generating ("Previous invocation still processing. Wait
 * for done=true."), and every failed clone leaks its session.
 *
 * So every generation announces itself with [begin]/[end], callbacks hand
 * their follow-up work to [worker], and a snapshot waits for [idle] before it
 * clones.
 */
internal class SessionGate {

  /** One thread for everything that must not run in a MediaPipe callback. */
  val worker: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
    Thread(runnable, "mediapipe-session").apply { isDaemon = true }
  }

  private val lock = ReentrantLock()
  private val idle = lock.newCondition()
  private var generating = 0

  /** Sessions that could not be closed because a session of this engine was
   *  generating. They belong to the engine, so they outlive the session that
   *  dropped them and are closed at the next idle point. Guarded by [lock]. */
  private val orphans = ArrayList<LlmInferenceSession>()

  /** [orphans] and those a pass is closing right now. Guarded by [lock]. */
  private var open = 0

  /** [shutdown] was called. Guarded by [lock]. */
  private var shutDown = false

  /**
   * Closes [old] now if the engine allows it. A close that fails because the
   * engine is generating keeps it for [closeOrphans]; any other failure is
   * final (the session is gone or never will close) and is logged, not retried.
   */
  fun release(old: LlmInferenceSession) {
    // One step under the lock: "busy" and the queueing cannot be split by the
    // last end(), which takes the same lock and so always sees the session. An
    // idle engine is closed here too, and no generation can begin meanwhile.
    lock.withLock {
      val busy = generating > 0
      afterBusyDecision?.invoke()
      if (busy || !tryClose(old)) {
        orphans.add(old)
        open++
      }
    }
  }

  /** Test hook: runs between the decision that a session is busy and its
   *  enqueueing, to interleave a final [end] exactly there. */
  @Volatile
  internal var afterBusyDecision: (() -> Unit)? = null

  /** Returns false only when the close failed because the engine is busy;
   *  that is logged when [reportBusy]. */
  private fun tryClose(old: LlmInferenceSession, reportBusy: Boolean = true): Boolean {
    try {
      old.close()
    } catch (e: Exception) {
      if (e.message?.contains(BUSY_MARKER) == true) {
        if (reportBusy) {
          Log.w(TAG, "The engine is busy; a session stays open until it is idle", e)
        }
        return false
      }
      Log.w(TAG, "Could not close a session", e)
    }
    return true
  }

  /**
   * Closes what [release] had to keep. Never on a MediaPipe thread.
   *
   * MediaPipe can still hold its invocation lock for a moment after the last
   * [end] (the callback that ended the generation is still returning), so a
   * close may fail as busy with no generation counted. Such a pass is retried
   * after a growing delay ([retryDelayMs]), at most [MAX_RETRIES] times, and
   * only while the engine stays idle; after the last, the sessions wait for the
   * next [end] or for [shutdown], which starts the retries again. [attempt]
   * counts the retries; only the first pass logs a busy close.
   */
  fun closeOrphans(attempt: Int = 0) {
    val wasShutDown: Boolean
    val batch = lock.withLock {
      wasShutDown = shutDown
      orphans.toList().also { orphans.clear() }
    }
    val kept = batch.filterNot { tryClose(it, reportBusy = attempt == 0) }
    lock.withLock {
      open -= batch.size - kept.size
      idle.signalAll()
    }
    if (kept.isEmpty()) return
    // Kept under the lock that end() takes: when the engine went idle while
    // these closes failed, that end() saw no orphans and scheduled nothing, so
    // the retry is scheduled here.
    lock.withLock {
      orphans.addAll(kept)
      // shutdown() came while this pass held the sessions, so it did not see
      // them: they get the retries it starts.
      if (shutDown && !wasShutDown) return scheduleCloseOrphans()
      if (generating > 0) return // its end() schedules the next pass
      if (attempt >= MAX_RETRIES) {
        Log.w(TAG, "${kept.size} session(s) still busy after $MAX_RETRIES retries; " +
            if (shutDown) "the model's memory stays in use until the process ends"
            else "closed at the next idle point")
        return
      }
      try {
        RETRY_TIMER.schedule(
          { scheduleCloseOrphans(attempt + 1) },
          retryDelayMs(attempt),
          TimeUnit.MILLISECONDS,
        )
      } catch (_: RejectedExecutionException) {
        // The process is going away.
      }
    }
  }

  /** Queues a pass on [worker], or on the retry timer's thread once the engine
   *  closed: MediaPipe frees an engine only with its last session, so an orphan
   *  left open would keep the model in memory. */
  private fun scheduleCloseOrphans(attempt: Int = 0) {
    try {
      worker.execute { closeOrphans(attempt) }
    } catch (_: RejectedExecutionException) {
      RETRY_TIMER.execute { closeOrphans(attempt) }
    }
  }

  /** Ends the worker thread; the engine has closed. No [end] follows, so the
   *  orphans still open are closed now. */
  fun shutdown() {
    worker.shutdown()
    lock.withLock {
      shutDown = true
      if (orphans.isNotEmpty()) scheduleCloseOrphans()
    }
  }

  /** Waits until every session [release] kept is closed. False if one is still
   *  open after [timeoutMillis], which is longer than all retries take. */
  fun awaitOrphans(timeoutMillis: Long = 5_000): Boolean {
    var remaining = TimeUnit.MILLISECONDS.toNanos(timeoutMillis)
    lock.withLock {
      while (open > 0) {
        if (remaining <= 0) return false
        remaining = idle.awaitNanos(remaining)
      }
      return true
    }
  }

  /** A generation is starting; [end] must follow exactly once. */
  fun begin() {
    lock.withLock { generating++ }
  }

  /** A generation is over, however it ended. */
  fun end() {
    lock.withLock {
      if (generating > 0) generating--
      if (generating == 0) {
        idle.signalAll()
        if (orphans.isNotEmpty()) scheduleCloseOrphans()
      }
    }
  }

  /**
   * Waits until no generation of this engine is running, so a clone neither
   * fails nor leaks. Returns false if one was still running after
   * [timeoutMillis]: the caller then knows its clone may fail for that reason
   * rather than because the session is dead.
   */
  fun awaitIdle(timeoutMillis: Long = 30_000, givenUp: () -> Boolean = { false }): Boolean {
    var remaining = TimeUnit.MILLISECONDS.toNanos(timeoutMillis)
    lock.withLock {
      while (generating > 0) {
        if (remaining <= 0 || givenUp()) return false
        remaining = idle.awaitNanos(remaining)
      }
      return true
    }
  }

  /** Wakes every [awaitIdle], which then asks its `givenUp` again: a session
   *  that closed while its call waited. */
  fun wake() {
    lock.withLock { idle.signalAll() }
  }

  internal companion object {
    private const val TAG = "SessionGate"
    private const val BUSY_MARKER = "Previous invocation still processing"

    /** Retries of a pass whose closes failed as busy with the engine idle. */
    const val MAX_RETRIES = 8

    /** 10 ms, doubling, at most 1 s: 2.27 s over all [MAX_RETRIES]. */
    fun retryDelayMs(attempt: Int): Long = minOf(10L shl minOf(attempt, 16), 1_000L)

    /** Waits out a retry's delay; the pass itself runs on the engine's worker
     *  while it has one. */
    private val RETRY_TIMER = Executors.newSingleThreadScheduledExecutor { r ->
      Thread(r, "mediapipe-session-retry").apply { isDaemon = true }
    }
  }
}
