package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import java.util.concurrent.Executor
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

  /** Ends the worker thread; the engine is going away. */
  fun shutdown() {
    worker.shutdown()
  }

  /** A generation is starting; [end] must follow exactly once. */
  fun begin() {
    lock.withLock { generating++ }
  }

  /** A generation is over, however it ended. */
  fun end() {
    lock.withLock {
      if (generating > 0) generating--
      if (generating == 0) idle.signalAll()
    }
  }

  /**
   * Waits until no generation of this engine is running, so a clone neither
   * fails nor leaks. Returns false if one was still running after
   * [timeoutMillis]: the caller then knows its clone may fail for that reason
   * rather than because the session is dead.
   */
  fun awaitIdle(timeoutMillis: Long = 30_000): Boolean {
    var remaining = TimeUnit.MILLISECONDS.toNanos(timeoutMillis)
    lock.withLock {
      while (generating > 0) {
        if (remaining <= 0) return false
        remaining = idle.awaitNanos(remaining)
      }
      return true
    }
  }
}
