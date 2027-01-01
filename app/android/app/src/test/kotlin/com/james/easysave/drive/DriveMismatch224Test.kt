package com.james.easysave.drive

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog

/** Every reason has a line in the log, the rarest first (build 224). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveMismatch224Test {
    private val day = 24L * 3600L * 1000L
    private lateinit var store: DriveUploadStore

    @Before
    fun setUp() {
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "mismatch224_${System.nanoTime()}.db")
        ShadowLog.clear()
    }

    @After
    fun tearDown() = store.close()

    private fun files(reason: String, count: Int, name: String = reason) = (1..count).map {
        DriveMismatch("xhs:$name$it#1:main", "drv", "xhs:$name$it", "image", reason, "cached", "cached")
    }

    /** DriveLog and NativeLog both print a line. */
    private fun lines() = ShadowLog.getLogs().map { it.msg }
        .filter { it.contains("blocked_file") }.map { it.substring(it.indexOf("blocked_file")) }.distinct()

    private fun reasons() = lines().mapNotNull { Regex("reason=(\\w+)").find(it)?.groupValues?.get(1) }

    @Test
    fun rareReasonsComeFirstAndEachHasALine() {
        val all = files("local_smaller", 53) + files("local_larger", 3) + files("local_md5", 1)
        recordMismatches(store, all, emptyList(), now = day)

        assertEquals(listOf("local_md5", "local_larger", "local_smaller"), reasons().take(3))
        assertEquals(20, reasons().size)
        assertEquals("blocked_file more=37", lines().last())
    }

    @Test
    fun theRemainingLinesGoToNewFilesFirstWithoutRepeating() {
        val old = files("local_md5", 2) + files("local_smaller", 30)
        recordMismatches(store, old, emptyList(), now = day)
        ShadowLog.clear()
        val new = files("local_smaller", 5, name = "new")

        recordMismatches(store, old + new, emptyList(), now = 3 * day)

        val shown = lines().dropLast(1)
        assertEquals(20, shown.size)
        assertEquals("local_md5", reasons().first())
        // The line for the common reason is a new file, and the other new ones follow.
        assertEquals(
            new.map { DriveLog.shortHash(it.assetId) },
            shown.subList(1, 6).map { it.substringAfter("asset=").substringBefore(' ') },
        )
        assertEquals("blocked_file more=17", lines().last())
    }

    @Test
    fun aShortListIsWrittenCompletely() {
        recordMismatches(store, files("local_smaller", 4) + files("local_md5", 1), emptyList(), now = day)

        assertEquals(listOf("local_md5") + List(4) { "local_smaller" }, reasons())
        assertFalse(lines().any { "more=" in it })
    }
}
