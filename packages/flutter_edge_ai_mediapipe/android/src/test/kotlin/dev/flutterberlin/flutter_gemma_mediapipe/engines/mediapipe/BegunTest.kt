package dev.flutterberlin.flutter_gemma_mediapipe.engines.mediapipe

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import java.util.concurrent.Executor

/** A generation begun on the platform thread and taken by the queued start. */
class BegunTest {

    /** A session's HeldCancel that counts its sends and its dropped stops. */
    private class Owner {
        var cancels = 0
        var dropped = 0
        val held = HeldCancel({ cancels++ }, Executor { it.run() }, { dropped++ })
        var givenBack = 0
        /** The generation the last [begin] began. */
        var begun: HeldCancel.Generation? = null
        fun begin(): Begun {
            val g = held.started().also { begun = it }
            return Begun.of(this, g) { givenBack++; held.refused(it) }
        }
    }

    @Test
    fun theSessionItWasBegunOnTakesIt() {
        val a = Owner()
        val begun = a.begin()
        a.held.request()
        val g = begun.takeFor(a)
        assertSame("not the begun generation", a.begun, g)
        a.held.confirmed(g!!)
        begun.abandon()
        assertEquals("abandoned after it was taken", 0, a.givenBack)
        a.held.reported(g)
        assertEquals("the stop before the start was lost", 1, a.cancels)
    }

    @Test
    fun aReplacedSessionGivesTheGenerationBackToTheOriginal() {
        val a = Owner()
        val b = Owner()
        val begun = a.begin()
        assertNull("taken by another session", begun.takeFor(b))
        assertEquals(1, a.givenBack)
        a.held.request()
        assertEquals("the original session still has a generation running", 1, a.dropped)
        assertEquals(0, b.givenBack)
    }

    @Test
    fun abandonGivesItBackOnce() {
        val a = Owner()
        val begun = a.begin()
        begun.abandon()
        begun.abandon()
        assertNull(begun.takeFor(a))
        assertEquals(1, a.givenBack)
        a.held.request()
        assertEquals(1, a.dropped)
        assertEquals(0, a.cancels)
    }

    @Test
    fun aSessionThatIsNotMediaPipesBeginsNothing() {
        val begun = Begun.on(null)
        assertNull(begun.takeFor(Any()))
        begun.abandon()
    }
}
