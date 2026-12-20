package com.james.easysave.playback

import org.junit.Assert.*
import org.junit.Test

class Playback186Test {
    @Test fun firstFrameAndRebufferingAreNotPauses() {
        for (first in listOf(false, true)) {
            val state = TrimState.of(paused = false, firstFrame = first, playing = false)
            assertEquals(TrimState.LOADING, state)
            assertFalse(state.shouldRelease(15, background = false))
        }
        assertEquals(TrimState.LOADING, TrimState.of(false, false, true))
    }

    @Test fun activeForegroundSessionSurvivesEveryTrimLevel() {
        val playing = TrimState.of(false, true, true)
        assertEquals(TrimState.PLAYING, playing)
        for (state in listOf(TrimState.LOADING, playing)) {
            for (level in listOf(0, 5, 10, 15, 20, 40, 60, 80)) {
                assertFalse(state.shouldRelease(level, background = false))
            }
        }
    }

    @Test fun explicitPauseReleasesAtCriticalEvenBeforeFirstFrame() {
        for (first in listOf(false, true)) {
            val state = TrimState.of(paused = true, firstFrame = first, playing = false)
            assertEquals(TrimState.PAUSED, state)
            assertFalse(state.shouldRelease(10, background = false))
            assertTrue(state.shouldRelease(15, background = false))
        }
    }

    @Test fun hiddenUiReleasesBackgroundSession() {
        for (level in listOf(20, 40, 60, 80)) {
            assertTrue(TrimState.PAUSED.shouldRelease(level, background = true))
        }
        assertFalse(TrimState.PAUSED.shouldRelease(5, background = true))
    }
}
