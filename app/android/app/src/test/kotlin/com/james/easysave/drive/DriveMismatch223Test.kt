package com.james.easysave.drive

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog

/** The log of files that differ from their backup (build 223). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveMismatch223Test {
    private val day = 24L * 3600L * 1000L
    private lateinit var store: DriveUploadStore

    @Before
    fun setUp() {
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "mismatch223_${System.nanoTime()}.db")
        ShadowLog.clear()
    }

    @After
    fun tearDown() = store.close()

    private fun file(id: String = "p1", drive: String = "drv") = DriveMismatch(
        "xhs:$id#1:main", drive, "xhs:$id", "video", "local_smaller", "after_upload", "none",
    )

    /** DriveLog and NativeLog both print a line. */
    private fun lines() = ShadowLog.getLogs().map { it.msg.substringAfter("] ", it.msg) }
        .filter { it.contains("blocked_file") }.map { it.substring(it.indexOf("blocked_file")) }.distinct()

    @Test
    fun oneLineWithTheHashesOfTheDriveLogAndNothingElse() {
        recordMismatches(store, listOf(file()), emptyList(), now = 10 * day)

        val line = lines().single()
        assertTrue(line, line.contains("asset=${DriveLog.shortHash("xhs:p1#1:main")} "))
        assertTrue(line, line.contains("post=${DriveLog.shortHash("xhs:p1")} "))
        assertTrue(line, line.contains("type=video reason=local_smaller first_seen=1970-01-11 time=after_upload source=none"))
        assertFalse(line, line.contains("p1#") || line.contains("drv"))
    }

    @Test
    fun theFirstDateStaysUntilTheFileAgreesOrDriveHasAnotherOne() {
        assertEquals(1 * day to true, store.mismatchSeen("xhs:p1#1:main", "drv", 1 * day))
        assertEquals(1 * day to false, store.mismatchSeen("xhs:p1#1:main", "drv", 5 * day))
        assertEquals(6 * day to true, store.mismatchSeen("xhs:p1#1:main", "other", 6 * day))

        // Only this item, not `#10` of the same post.
        store.mismatchSeen("xhs:p1#10:main", "ten", 6 * day)
        recordMismatches(store, emptyList(), listOf("xhs:p1#1"), now = 7 * day)
        assertEquals(8 * day to true, store.mismatchSeen("xhs:p1#1:main", "other", 8 * day))
        assertEquals(6 * day to false, store.mismatchSeen("xhs:p1#10:main", "ten", 8 * day))
    }

    @Test
    fun atMostTwentyLinesAndNewFilesFirst() {
        val old = (1..20).map { file("old$it") }
        recordMismatches(store, old, emptyList(), now = day)
        ShadowLog.clear()

        recordMismatches(store, old + file("new"), emptyList(), now = 3 * day)

        assertEquals(21, lines().size)
        assertTrue(lines().first().contains("asset=${DriveLog.shortHash("xhs:new#1:main")} "))
        assertTrue(lines().last().endsWith("more=1"))
    }

    @Test
    fun incompleteEntriesAreIgnored() {
        assertEquals(null, DriveMismatch.of(null))
        assertEquals(null, DriveMismatch.of(mapOf("type" to "image")))
        assertEquals("a", DriveMismatch.of(mapOf("assetId" to "a"))!!.assetId)
    }
}
