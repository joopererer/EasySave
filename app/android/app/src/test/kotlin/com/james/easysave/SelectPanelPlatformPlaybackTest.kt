package com.james.easysave

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SelectPanelPlatformPlaybackTest {
    @Test fun nativePickerStillRoutesVideosAndLivePhotosToVideoPreview() {
        assertTrue(previewUsesVideo(video = true, live = false))
        assertTrue(previewUsesVideo(video = false, live = true))
        assertFalse(previewUsesVideo(video = false, live = false))
    }
}
