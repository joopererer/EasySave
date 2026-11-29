package com.james.easysave.transfer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Unit tests for the "传输完成" summary debounce (build 108 P1-3 fix).
 *
 * The real-device bug: between "download finished" and "upload started" the
 * previous round's summary flashed for a moment before switching to "传输中".
 * The debouncer must delay the summary and let a new round cancel it.
 */
class SummaryDebouncerTest {

    private class FakeClock(var now: Long = 0L) {
        fun advance(ms: Long) {
            now += ms
        }
    }

    @Test
    fun `summary fires about delayMs after the round goes idle`() {
        val clock = FakeClock()
        val debouncer = SummaryDebouncer(delayMs = 3_000L) { clock.now }

        debouncer.onIdle(hasWork = true)
        assertEquals(3_000L, debouncer.fireTimeMs)
        assertTrue(debouncer.hasPending)

        assertFalse("not due yet", debouncer.fireAt(0L))
        assertFalse("not due one ms short", debouncer.fireAt(2_999L))

        clock.advance(3_000L)
        assertTrue("due at 3s", debouncer.fireAt(clock.now))
        assertFalse("pending cleared after firing", debouncer.hasPending)
        assertNull(debouncer.fireTimeMs)
    }

    @Test
    fun `upload enqueued within 1s cancels the pending summary`() {
        // Download finishes at t=0 -> summary scheduled for t=3000.
        val clock = FakeClock()
        val debouncer = SummaryDebouncer(delayMs = 3_000L) { clock.now }
        debouncer.onIdle(hasWork = true)
        assertTrue(debouncer.hasPending)

        // At t=1000 an upload task is enqueued (a new round starts).
        clock.advance(1_000L)
        debouncer.onActivity()
        assertFalse("new round cancels the summary", debouncer.hasPending)

        // Even when the original 3s deadline passes, no summary is shown.
        clock.advance(2_000L) // t=3000
        assertFalse("summary must not fire after a new round started", debouncer.fireAt(clock.now))
    }

    @Test
    fun `repeated idle notifications do not push the fire time out`() {
        val clock = FakeClock()
        val debouncer = SummaryDebouncer(delayMs = 3_000L) { clock.now }

        debouncer.onIdle(hasWork = true) // fire at 3000
        clock.advance(1_000L)
        debouncer.onIdle(hasWork = true) // progress tick while idle: must NOT reschedule
        assertEquals(3_000L, debouncer.fireTimeMs)

        clock.advance(2_000L)
        assertTrue(debouncer.fireAt(clock.now)) // fires at 3000, not 4000
    }

    @Test
    fun `no finished work never schedules a summary`() {
        val debouncer = SummaryDebouncer(delayMs = 3_000L) { 0L }
        debouncer.onIdle(hasWork = false)
        assertFalse(debouncer.hasPending)
        assertFalse(debouncer.fireAt(10_000L))
    }

    @Test
    fun `round restart after summary shown schedules a fresh summary`() {
        val clock = FakeClock()
        val debouncer = SummaryDebouncer(delayMs = 3_000L) { clock.now }

        debouncer.onIdle(hasWork = true)
        clock.advance(3_000L)
        assertTrue(debouncer.fireAt(clock.now))

        // A new round runs, then idle again -> a brand new summary deadline.
        debouncer.onActivity()
        clock.advance(5_000L) // t=8000
        debouncer.onIdle(hasWork = true)
        assertEquals(11_000L, debouncer.fireTimeMs)
    }
}
