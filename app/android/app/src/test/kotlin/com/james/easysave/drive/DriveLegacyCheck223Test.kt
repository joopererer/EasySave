package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** The comparison of old backups that have no proof of their upload (build 223). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveLegacyCheck223Test {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler
    private val files = HashMap<String, ResolvedDriveSource>()
    private val read = mutableListOf<String>()
    private val waits = mutableListOf<String>()
    private val pauses = ArrayDeque<String?>()
    private var settled = 0
    private var onRead: (String) -> Unit = {}

    private inner class Phone(val id: String, val bytes: ByteArray?) : DriveUploadSource {
        override val totalSize = bytes?.size?.toLong() ?: 3L
        override fun openInputStream(offset: Long): InputStream {
            read += id
            onRead(id)
            return ByteArrayInputStream(bytes ?: throw IOException())
        }
    }

    @Before
    fun setUp() {
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "legacy223_${System.nanoTime()}.db")
        scheduler = newScheduler()
    }

    private fun newScheduler() = DriveUploadScheduler(
        store, store, DriveApiClient(),
        object : DriveTokenProvider {
            override suspend fun getAccessToken() = error("no request expected")
            override suspend fun refreshAccessToken(failedToken: String) = error("no request expected")
        },
        { files[it] },
        object : NetworkCapabilityChecker { override fun isDefaultNetworkValidated() = true },
        scope,
    )

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        store.close()
    }

    private fun md5(text: ByteArray) =
        MessageDigest.getInstance("MD5").digest(text).joinToString("") { "%02x".format(it) }

    private fun asset(id: String, role: String = "main") = "xhs:$id#1:$role"

    private fun backup(
        id: String, cloud: String? = "abc", phone: String? = "abc", video: Boolean = false, role: String = "main",
    ) {
        val media = if (role == "main") id else "$id.$role"
        if (phone != null) files[media] = source(media, phone.toByteArray())
        store.upsertJob(
            DriveUploadJob(
                asset(id, role), media, "xhs", id, 1, role, "f", if (video) "video/mp4" else "image/jpeg", 1L, 3,
                state = DriveJobState.DONE, driveFileId = "drv_$media", md5 = cloud?.let { md5(it.toByteArray()) },
                uploadedBytes = 3, needsCheck = true,
            ),
        )
    }

    private fun source(id: String, bytes: ByteArray?) =
        ResolvedDriveSource(Phone(id, bytes), bytes?.size?.toLong() ?: 3L, "", "f", 5L)

    private fun check() = runBlocking {
        DriveLegacyCheck(
            store, scheduler, { files[it] }, { pauses.removeFirstOrNull() }, { settled++ },
            { waits += it }, Dispatchers.IO,
        ).run()
    }

    private fun job(id: String, role: String = "main") = store.getJob(asset(id, role))!!

    @Test
    fun theSameContentIsReleasable_andNothingElseChanges() {
        backup("a")
        val before = job("a")
        assertTrue(check())
        assertEquals(before.copy(needsCheck = false), job("a"))
        assertEquals(1, settled)
        assertFalse("nothing left", check())
        assertEquals(1, settled)
    }

    @Test
    fun otherContentIsOnlyMarked() {
        backup("a", phone = "xyz")
        backup("b", phone = "ab")
        backup("c", phone = "abcd")
        check()
        assertEquals(
            listOf("local_md5", "local_smaller", "local_larger"),
            listOf("a", "b", "c").map { job(it).reason },
        )
        for (id in listOf("a", "b", "c")) {
            assertEquals(DriveJobState.SKIPPED, job(id).state)
            assertFalse(job(id).needsCheck)
            assertEquals("drv_$id", job(id).driveFileId)
        }
        assertFalse("nothing is queued", scheduler.isBusy())
        assertEquals("a size needs no reading", listOf("a"), read)
    }

    @Test
    fun theMd5OfTheDriveFileCounts_notTheStoredOne() {
        backup("a", cloud = "xyz")
        store.upsertRemoteMediaCache(
            DriveCachedRemoteMedia("drv_a", asset("a"), 3, md5("abc".toByteArray()).uppercase()),
        )
        check()
        assertEquals(DriveJobState.DONE, job("a").state)
        assertFalse(job("a").needsCheck)
    }

    @Test
    fun whatCannotBeComparedStaysMarked() {
        backup("no_md5", cloud = null)
        backup("gone", phone = null)
        backup("broken")
        files["broken"] = source("broken", null)
        check()
        for (id in listOf("no_md5", "gone", "broken")) {
            assertEquals(DriveJobState.DONE, job(id).state)
            assertTrue(id, job(id).needsCheck)
        }
    }

    @Test
    fun photosFirst_andPausesAreWaitedFor() {
        backup("v", video = true)
        backup("p")
        pauses.addAll(listOf("battery", "transfer", null))
        check()
        assertEquals(listOf("battery", "transfer"), waits)
        assertEquals(listOf("p", "v"), read)
        assertNull(DriveLegacyCheck.status)
    }

    @Test
    fun aLargeFileMakesWayWhileItIsRead() {
        backup("a")
        val large = ByteArray(9 * 1024 * 1024) { 1 }
        files["a"] = source("a", large)
        store.upsertJob(job("a").copy(md5 = md5(large), expectedSize = large.size.toLong()))
        // Free at the start, busy at the first break.
        pauses.addAll(listOf(null, "transfer", null))
        check()
        assertEquals(listOf("transfer"), waits)
        assertFalse(job("a").needsCheck)
    }

    @Test
    fun anInterruptedCheckGoesOnWithTheRest() {
        for (id in listOf("a", "b", "c")) backup(id)
        onRead = { if (read.size > 1) throw CancellationException("process ends") }
        runCatching { check() }
        assertEquals(2, store.getAllJobs().count { it.needsCheck })
        onRead = {}
        read.clear()
        // As after a restart: marks come from the database.
        scheduler = newScheduler()
        check()
        assertEquals(2, read.size)
        assertEquals(0, store.getAllJobs().count { it.needsCheck })
    }

    @Test
    fun aKnownMd5IsNotReadAgain() {
        backup("a")
        store.putLocalMd5("a", 3, 5, md5("abc".toByteArray()))
        check()
        assertTrue(read.isEmpty())
        assertFalse(job("a").needsCheck)
    }

    @Test
    fun aBackupReplacedMeanwhileIsLeftAlone() {
        backup("a", phone = "xyz")
        onRead = { store.upsertJob(job("a").copy(driveFileId = "newer")) }
        check()
        assertEquals(DriveJobState.DONE, job("a").state)
        assertTrue(job("a").needsCheck)
    }

    @Test
    fun aMissingSourceFileNeverHoldsBackItsPhoto_unlessThePhotoIsMissingToo() {
        backup("a")
        backup("a", phone = null, role = "xmp")
        backup("b", phone = null)
        backup("b", phone = null, role = "xmp")
        check()
        assertFalse(job("a", "xmp").needsCheck)
        assertFalse(job("a").needsCheck)
        assertTrue(job("b", "xmp").needsCheck)
    }

    @Test
    fun aRecordStaysMarkedThroughOtherChanges() {
        backup("a")
        scheduler = newScheduler()
        scheduler.markJobState(asset("a"), DriveJobState.CLOUD_MISSING, "cloud_missing", "drv_a")
        assertTrue(job("a").needsCheck)
        assertFalse(job("a").copy(needsCheck = true).settled(null).needsCheck)
    }
}
