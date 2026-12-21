package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import dev.flutterberlin.flutter_gemma_mediapipe.engines.InferenceSession

/**
 * A generation begun on the platform channel's thread, before its start is
 * queued: a stop that Dart sends right after the start reaches its handler
 * after this, so it is held for the generation instead of being dropped as
 * idle, whichever order the queued work then runs in.
 *
 * The queued work takes the generation with [takeFor]; whatever ends that work
 * without a start (a failure, a cancelled job, a replaced session) calls
 * [abandon], which gives it back to the session it was begun on.
 */
internal class Begun private constructor(
    private val owner: Any?,
    private val generation: HeldCancel.Generation?,
    private val giveBack: (HeldCancel.Generation) -> Unit,
) {
    private val lock = Any()
    private var open = generation != null

    /** The begun generation when [s] is the session it was begun on. Another
     *  session (the one asked for was replaced meanwhile) starts its own, and
     *  this one is given back. */
    fun takeFor(s: Any): HeldCancel.Generation? {
        val taken = synchronized(lock) {
            if (s === owner && open) {
                open = false
                true
            } else {
                false
            }
        }
        if (taken) return generation
        abandon()
        return null
    }

    /** The start will not come. Safe to call more than once, and after
     *  [takeFor] (then it does nothing). */
    fun abandon() {
        val g = synchronized(lock) {
            if (!open) return
            open = false
            generation
        } ?: return
        giveBack(g)
    }

    companion object {
        /** Begins a generation on [s] when it is a MediaPipe session. */
        fun on(s: InferenceSession?): Begun {
            val mp = s as? MediaPipeSession ?: return of(null, null) {}
            return of(mp, mp.beginGeneration(), mp::abandonGeneration)
        }

        /** [generation] begun on [owner]; [giveBack] is its abandon. */
        fun of(
            owner: Any?,
            generation: HeldCancel.Generation?,
            giveBack: (HeldCancel.Generation) -> Unit,
        ) = Begun(owner, generation, giveBack)
    }
}
