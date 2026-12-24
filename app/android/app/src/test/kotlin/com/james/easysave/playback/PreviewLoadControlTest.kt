package com.james.easysave.playback

import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.source.SinglePeriodTimeline
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Build 196: how far a playing preview is loaded ahead. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PreviewLoadControlTest {
    private val control = PreviewLoadControl(limited = false).also { it.onPrepared(PlayerId.UNSET) }

    private val timeline = SinglePeriodTimeline(60_000_000L, true, false, false, null,
        MediaItem.fromUri("preview:///clip.mp4"))

    private fun loads(seconds: Double) = control.shouldContinueLoading(LoadControl.Parameters(
        PlayerId.UNSET, timeline, MediaPeriodId(timeline.getUidOfPeriod(0)), 0L, (seconds * 1_000_000).toLong(),
        1f, true, false, C.TIME_UNSET, C.TIME_UNSET))

    @Test fun meteredStopsAtFifteenSecondsAndGoesOnBelowTen() {
        control.metered = true
        assertTrue(loads(0.0))
        assertTrue(loads(14.9))
        assertFalse(loads(15.0))
        assertFalse(loads(10.0))
        assertTrue(loads(9.9))
        assertTrue(loads(14.9))
    }

    @Test fun aFreeNetworkKeepsTheDefault() {
        assertTrue(loads(0.0))
        assertTrue(loads(40.0))
        assertFalse(loads(51.0))
    }

    @Test fun leavingTheMeteredNetworkLoadsAtOnce() {
        control.metered = true
        assertTrue(loads(5.0))
        assertFalse(loads(20.0))
        control.metered = false
        assertTrue(loads(20.0))
    }

    @Test fun readingAheadKeepsItsThreeSeconds() {
        control.limited = true
        control.metered = true
        assertTrue(loads(2.9))
        assertFalse(loads(3.0))
    }
}
