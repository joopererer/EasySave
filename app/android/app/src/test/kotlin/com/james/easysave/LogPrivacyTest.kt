package com.james.easysave

import com.james.easysave.drive.DriveLog
import com.james.easysave.transfer.TransferLog
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LogPrivacyTest {
    @Test fun androidMatchesDartUtf8Sha256Vectors() {
        for ((value, digest) in mapOf(
            "" to "e3b0c442", "abc" to "ba7816bf", "69215707" to "4c1f6cbd",
            "ＡＢＣ旅行" to "e76847f6", "AbC" to "482e1ae7", " abc " to "3eaf1941",
        )) {
            assertEquals(digest, LogSanitizer.shortHash(value))
            assertEquals(digest, DriveLog.shortHash(value))
        }
        assertEquals("post=4c1f6cbd", LogSanitizer.scrub("post=69215707"))
    }

    @Test fun scrubPreservesOnlyHostAndRedactsThumbnailAndPairIdentifiers() {
        assertEquals("sns-webpic-qc.xhscdn.com", LogSanitizer.scrub("https://sns-webpic-qc.xhscdn.com/a/b?x=1"))
        assertEquals("author=<redacted> url=site.test",
            LogSanitizer.scrub("authorName=Jane Doe url=HTTPS://user@site.test:8443/@Jane/abc?token=value#fragment"))
        val key = "xhs:69215707:1:thumb"
        assertEquals("[ThumbLoad] key=${LogSanitizer.shortHash(key)}", LogSanitizer.scrub("[ThumbLoad] key=$key"))
        val clean = TransferLog.cleanMessage("[XFER] finish_timing pairId=69215707#1-uuid job=x")
        assertFalse(clean.contains("69215707"))
        assertFalse(clean.contains("uuid"))
    }

    @Test fun sharedTextReportsOnlyPlatformAndDigest() {
        val link = "https://www.xiaohongshu.com/explore/69215707000000002a019d88"
        val summary = LogSanitizer.summarize("Jane Doe $link", RuntimeEnvironment.getApplication())
        assertEquals("platform=xhs first=${LogSanitizer.shortHash(link)}", summary)
    }
}
