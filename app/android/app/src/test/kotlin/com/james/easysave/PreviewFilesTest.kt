package com.james.easysave

import java.io.File
import java.io.IOException
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class PreviewFilesTest {
    private val hour = 60 * 60 * 1000L
    private val now = System.currentTimeMillis()
    private val root = kotlin.io.path.createTempDirectory("preview193").toFile().canonicalFile
    private val files = PreviewFiles(root, limit = 100)

    @After fun clean() { root.deleteRecursively() }

    private fun left(name: String, size: Int, age: Long) = File(root, name).apply {
        writeBytes(ByteArray(size))
        setLastModified(now - age)
    }

    private fun parked(size: Int, age: Long): File {
        val file = files.acquire(false)
        files.reserve(file, size.toLong())
        file.writeBytes(ByteArray(size))
        files.park(file)
        file.setLastModified(now - age)
        return file
    }

    private val panelName = "policy_preview_panel_0a1b.mp4"
    private val appName = "policy_preview_app_0a1c.mp4"

    @Test fun startupRemovesLeftoversAndPreviewsOlderThanADay() {
        val leftover = left("policy_preview_${(now - 2 * hour) * 1000}.mp4", 10, 2 * hour)
        val leftoverPanel = left("policy_preview_-12345.mp4", 10, 2 * hour)
        val old = left(appName, 10, 25 * hour)
        val recent = left(panelName, 10, 23 * hour)
        val shared = left("share_video.mp4", 10, 25 * hour)
        val processing = left("collision-1.mp4", 10, 25 * hour)

        files.startup(now, report = {})

        assertFalse(leftover.exists() || leftoverPanel.exists() || old.exists())
        assertTrue(recent.exists() && shared.exists() && processing.exists())
    }

    @Test fun theInventoryIsRecordedBeforeAnythingIsRemovedAndNamesNothing() {
        val created = now - 2 * hour
        val leftover = left("policy_preview_${created * 1000}.mp4", 10, 2 * hour)
        left("policy_preview_-12345.mp4", 20, 3 * hour)
        left("share_holiday.mp4", 30, 1 * hour)
        left("collision-1.mp4", 40, 1 * hour)
        val lines = mutableListOf<String>()
        var recorded = 0

        files.startup(now, report = { lines += it }) {
            recorded = lines.size
            assertTrue(leftover.exists())
        }

        assertEquals(5, recorded)
        assertEquals("event=inventory files=4 bytes=100", lines.first())
        assertTrue(lines.any {
            it == "event=item category=preview source=app bytes=10 " +
                "created=${java.time.Instant.ofEpochMilli(created)} createdFrom=name"
        })
        assertTrue(lines.any { "category=preview source=panel bytes=20" in it && "createdFrom=lastWrite" in it })
        assertTrue(lines.any { "category=share source=share bytes=30" in it })
        assertTrue(lines.any { "category=processing source=save bytes=40" in it })
        assertEquals("event=cleanup deleted=2 freedBytes=30 kept=2", lines.last())
        assertTrue(lines.none { "policy_preview" in it || "holiday" in it || root.path in it })
        // The export scrubs private data once more; the list must survive it.
        for (line in lines) assertEquals(line, LogSanitizer.scrub(line, preserveDigests = true))
    }

    @Test fun quotaReclaimsTheLeastRecentlyUsedPreviewFirst() {
        val oldest = parked(40, 3 * hour)
        val newer = parked(40, 1 * hour)
        val next = files.acquire(false)

        files.reserve(next, 50)

        assertFalse(oldest.exists())
        assertTrue(newer.exists() && next.exists())
    }

    @Test fun startupBringsRecentPreviewsUnderTheQuota() {
        val oldest = left(appName, 60, 3 * hour)
        val newest = left(panelName, 60, 1 * hour)
        files.startup(now, report = {})
        assertFalse(oldest.exists())
        assertTrue(newest.exists())
    }

    @Test fun activeSharedAndProcessedFilesAreNeverReclaimed() {
        val playing = files.acquire(false)
        files.reserve(playing, 60)
        playing.writeBytes(ByteArray(60))
        playing.setLastModified(now - 48 * hour)
        val shared = left("share_video.mp4", 90, 48 * hour)
        val processing = left("collision-1.mp4", 90, 48 * hour)
        files.startup(now, report = {})
        val next = files.acquire(true)

        assertThrows(IOException::class.java) { files.reserve(next, 50) }

        files.reserve(next, 40)
        assertTrue(playing.exists() && shared.exists() && processing.exists())
        files.release(shared)
        assertTrue(shared.exists())
    }

    @Test fun aParkedPreviewIsReusedUntilItIsReclaimed() {
        val file = parked(40, 1 * hour)
        assertTrue(files.reuse(file))
        val other = files.acquire(false)
        assertThrows(IOException::class.java) { files.reserve(other, 70) }
        assertTrue(file.exists())

        files.park(file)
        files.reserve(other, 70)
        assertFalse(files.reuse(file))
    }

    @Test fun closingAPreviewDeletesItsFile() {
        val playing = files.acquire(false)
        files.release(playing)
        assertFalse(playing.exists())
        val closed = parked(10, 0)
        files.release(closed)
        assertFalse(closed.exists())
        assertThrows(IOException::class.java) { files.reserve(closed, 1) }
    }
}
