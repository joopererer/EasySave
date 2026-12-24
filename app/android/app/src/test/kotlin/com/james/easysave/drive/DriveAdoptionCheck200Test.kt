package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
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
import java.io.ByteArrayInputStream
import java.io.IOException

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveAdoptionCheck200Test {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler
    private val files = HashMap<String, ResolvedDriveSource>()
    private val read = mutableListOf<String>()
    private var low = 0
    private var waited = 0
    private var stopAfter = Int.MAX_VALUE

    /** Its "content" is its own MD5. */
    private class Named(val id: String, val md5: String, override val totalSize: Long) : DriveUploadSource {
        override fun openInputStream(offset: Long) = ByteArrayInputStream(ByteArray(0))
    }

    @Before
    fun setUp() {
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "adopt200.db")
        scheduler = DriveUploadScheduler(
            store, store, DriveApiClient(),
            object : DriveTokenProvider {
                override suspend fun getAccessToken() = error("no request expected")
                override suspend fun refreshAccessToken(failedToken: String) = error("no request expected")
            },
            { files[it] },
            object : NetworkCapabilityChecker { override fun isDefaultNetworkValidated() = true },
            scope,
        )
    }

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        store.close()
    }

    private fun asset(id: String) = "xhs:$id#1:main"

    private fun adopt(id: String, md5: String = "same", local: String? = md5, size: Long = 100, video: Boolean = false) {
        if (local != null) phone(id, local, size)
        val job = DriveUploadJob(
            asset(id), id, "xhs", id, 1, "main", "a", if (video) "video/mp4" else "image/jpeg", 1L, 100,
            state = DriveJobState.DONE, reason = "adopted", driveFileId = "drv_$id", md5 = md5, queueHidden = true,
        )
        assertTrue(scheduler.registerAdopted(if (local == null) job else job.comparedBySize(size)))
    }

    private fun phone(id: String, md5: String, size: Long = 100, modified: Long = 5) {
        files[id] = ResolvedDriveSource(Named(id, md5, size), size, "", "a", modified)
    }

    private fun check() = runBlocking {
        DriveAdoptionCheck(store, scheduler, { files[it] }, { low > 0 }, { waited++; low-- }) { source ->
            if (read.size >= stopAfter) throw kotlinx.coroutines.CancellationException("process ends")
            source as Named
            read.add(source.id)
            if (source.md5 == "broken") throw IOException()
            source.md5
        }.run()
    }

    private fun job(id: String) = store.getJob(asset(id))!!

    @Test
    fun sameSizeWithAnotherMd5IsNotBackedUp() {
        adopt("a")
        adopt("b", md5 = "cloud", local = "phone")
        for (id in listOf("a", "b")) {
            assertTrue(job(id).unchecked)
            assertTrue("the post data still lists it", job(id).inCloud)
        }
        assertTrue(check())
        assertEquals(DriveJobState.DONE, job("a").state)
        assertEquals(DriveJobState.SKIPPED, job("b").state)
        assertEquals("local_md5", job("b").reason)
        assertFalse(job("b").queueHidden)
        assertFalse("nothing left", check())
    }

    @Test
    fun anotherSizeIsMarkedAtOnce_andAFileOnlyOnDriveIsBackedUp() {
        adopt("a", size = 60)
        adopt("b", size = 160)
        adopt("c", local = null)
        assertEquals("local_smaller", job("a").reason)
        assertEquals("local_larger", job("b").reason)
        assertEquals(DriveJobState.DONE, job("c").state)
        assertFalse(check())
        assertTrue(read.isEmpty())
    }

    @Test
    fun photosFirst_andALowBatteryPauses() {
        adopt("v", video = true)
        adopt("p")
        low = 3
        check()
        assertEquals(3, waited)
        assertEquals(listOf("p", "v"), read)
    }

    @Test
    fun anInterruptedCheckGoesOnWithTheRest() {
        for (id in listOf("a", "b", "c")) adopt(id)
        stopAfter = 1
        runCatching { check() }
        assertEquals(1, store.getAllJobs().count { it.state == DriveJobState.DONE })
        stopAfter = Int.MAX_VALUE
        check()
        assertEquals(listOf("a", "b", "c"), read.sorted())
        assertTrue(store.getAllJobs().all { it.state == DriveJobState.DONE })
    }

    @Test
    fun anUnchangedFileIsReadOnce_aChangedOneAgain() {
        adopt("a")
        check()
        store.deleteJob(asset("a"))
        scheduler.jobs.clear()
        adopt("a")
        check()
        assertEquals(listOf("a"), read)
        store.deleteJob(asset("a"))
        scheduler.jobs.clear()
        adopt("a")
        phone("a", "edited", modified = 9)
        check()
        assertEquals(listOf("a", "a"), read)
        assertEquals("local_md5", job("a").reason)
    }

    @Test
    fun anUnreadableFileStaysUnchecked_andBackupDoesNotQueueIt() {
        adopt("a", md5 = "same", local = "broken")
        check()
        assertTrue(job("a").unchecked)
        scheduler.enqueue(listOf(job("a").copy(state = DriveJobState.QUEUED, reason = null, driveFileId = null)))
        runBlocking { scheduler.awaitActorIdle() }
        assertTrue(job("a").unchecked)
    }

    @Test
    fun postDataIsWrittenWhileFilesAreUnchecked() {
        scheduler = DriveUploadScheduler(
            store, store, DriveApiClient(),
            object : DriveTokenProvider {
                override suspend fun getAccessToken() = error("no request expected")
                override suspend fun refreshAccessToken(failedToken: String) = error("no request expected")
            },
            { files[it] },
            object : NetworkCapabilityChecker { override fun isDefaultNetworkValidated() = false },
            scope,
            postJsonBuilder = { _, _ -> "{}" },
        )
        adopt("a")
        assertTrue(scheduler.enqueuePostJson("xhs", "a", "backfill"))

        // A new file of a post whose other file is still to be compared.
        adopt("b")
        val added = job("b").copy(assetId = "xhs:b#2:main", itemIndex = 2, state = DriveJobState.UPLOADING, reason = null)
        store.upsertJob(added)
        scheduler.jobs[added.assetId] = added
        scheduler.send(DriveSchedulerEvent.WorkerFinished(added.assetId, DriveJobState.DONE, driveFileId = "drv_b2"))
        // The post task is queued by a second event.
        runBlocking { repeat(2) { scheduler.awaitActorIdle() } }
        assertEquals(DriveJobState.DONE, store.getJob(added.assetId)?.state)
        assertTrue(scheduler.jobs.containsKey("post:xhs:b"))
    }

    @Test
    fun aRecordThatChangedMeanwhileIsLeftAlone() {
        adopt("a")
        val old = job("a")
        store.upsertJob(old.copy(mediaId = "other"))
        scheduler.jobs[old.assetId] = old.copy(mediaId = "other")
        scheduler.settleCheck(old, null)
        assertTrue(job("a").unchecked)
    }
}
