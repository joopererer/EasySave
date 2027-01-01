package com.james.easysave.drive

import android.content.Context
import android.net.Uri
import androidx.work.Configuration
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import com.james.easysave.PresentMediaInfo
import com.james.easysave.transfer.AndroidNetworkCapabilityChecker
import com.james.easysave.transfer.NetworkCapabilityChecker
import com.james.easysave.transfer.TransferService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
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
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

/** Uploads that wait for Wi-Fi without the service, and one JSON upload per post. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Build204Test {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private lateinit var server: MockWebServer
    private lateinit var work: WorkManagerImpl

    /** Bodies built for the post file, one per upload. */
    private val built = CopyOnWriteArrayList<String>()
    @Volatile private var thumbs = 0
    @Volatile private var beforeUploadEnds: (() -> Unit)? = null

    private class Network(@Volatile var wifi: Boolean) : NetworkCapabilityChecker {
        override fun isDefaultNetworkValidated() = true
        override fun isDefaultNetworkUnmetered() = wifi
    }

    private val token = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }

    @Before
    fun setUp() {
        server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                return when {
                    path.contains("/session/") -> {
                        val body = request.body!!.toByteArray()
                        beforeUploadEnds?.invoke()
                        val md5 = java.security.MessageDigest.getInstance("MD5").digest(body)
                            .joinToString("") { "%02x".format(it) }
                        MockResponse(code = 200, body = """{"id":"json","md5Checksum":"$md5","size":"${body.size}"}""")
                    }
                    path.contains("/upload") -> MockResponse.Builder().code(200)
                        .addHeader("Location", server.url("/session/1").toString()).build()
                    request.method == "GET" && path.endsWith("/files") -> MockResponse(code = 200, body = """{"files":[]}""")
                    else -> MockResponse(code = 200, body = """{"id":"folder","trashed":false}""")
                }
            }
        }
        server.start()
        work = WorkManagerImpl(
            context,
            Configuration.Builder().setDefaultProcessName(android.app.Application.getProcessName()).build(),
        )
        WorkManagerImpl.setDelegate(work)
        resetShared()
    }

    @After
    fun tearDown() {
        work.cancelAllWork().result.get(10, TimeUnit.SECONDS)
        resetShared()
        scope.cancel()
        server.close()
        WorkManagerImpl.setDelegate(null)
        work.closeDatabase()
    }

    private fun resetShared() {
        DriveUploadChannels::class.java.getDeclaredField("sharedScheduler").apply { isAccessible = true }.set(null, null)
        TransferService.sharedNetworkChecker = null
        DriveWaitingUploads.ended()
    }

    private fun media(index: Int, state: DriveJobState = DriveJobState.DONE) = DriveUploadJob(
        assetId = "xhs:p#$index:main", mediaId = "$index", platform = "xhs", postId = "p", itemIndex = index,
        role = "main", fileName = "$index.jpg", mimeType = "image/jpeg", downloadedAt = 1L, expectedSize = 1L,
        state = state, driveFileId = "d$index".takeIf { state == DriveJobState.DONE },
    )

    private fun scheduler(
        store: DriveUploadStore,
        network: NetworkCapabilityChecker = Network(true),
        holdMs: Long = 60_000L,
        pending: (() -> Boolean)? = { thumbs < 4 },
    ) = DriveUploadScheduler(
        jobStore = store, folderCache = store,
        apiClient = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload")),
        tokenProvider = token, mediaResolver = { null }, networkChecker = network, scope = scope,
        postJsonBuilder = { _, _ -> """{"schema":1,"thumbs":$thumbs}""".also(built::add) },
        thumbsPending = pending?.let { check -> { _, _ -> check() } },
        postHoldMs = holdMs,
    )

    private fun until(what: String, check: () -> Boolean) {
        val end = System.currentTimeMillis() + 10_000
        while (!check()) {
            if (System.currentTimeMillis() > end) error("timed out: $what")
            Thread.sleep(10)
        }
    }

    private fun DriveUploadScheduler.post() = jobs["post:xhs:p"]

    /** A post of four files whose last one has just been uploaded. */
    private fun finishMedia(sched: DriveUploadScheduler) = runBlocking {
        for (i in 1..4) sched.jobs["xhs:p#$i:main"] = media(i)
        sched.send(DriveSchedulerEvent.WorkerFinished("xhs:p#4:main", DriveJobState.DONE, driveFileId = "d4"))
        until("post task") { sched.post() != null }
        sched.awaitActorIdle()
    }

    @Test
    fun postOfSeveralFilesUploadsItsJsonOnce() = runBlocking {
        DriveUploadStore(context).use { store ->
            val sched = scheduler(store)
            finishMedia(sched)
            assertEquals(DriveJobState.QUEUED, sched.post()?.state)
            // The thumbnails can go now, although the post file is queued.
            assertFalse(sched.hasOtherWork())
            assertTrue(sched.holdSignal.tryReceive().isSuccess)
            for (i in 1..4) {
                assertTrue(built.isEmpty())
                thumbs = i
                sched.enqueuePostJson("xhs", "p", "cloud_thumb")
                sched.awaitActorIdle()
            }
            until("json") { sched.post()?.state == DriveJobState.DONE }
            sched.awaitActorIdle()
            assertEquals(listOf("""{"schema":1,"thumbs":4}"""), built.toList())
        }
    }

    @Test
    fun jsonDoesNotWaitForeverForAThumbnail() = runBlocking {
        DriveUploadStore(context).use { store ->
            val sched = scheduler(store, holdMs = 200L)
            finishMedia(sched)
            until("json") { sched.post()?.state == DriveJobState.DONE }
            assertEquals(1, built.size)
        }
    }

    @Test
    fun jsonGoesAtOnceWhenNoThumbnailIsMissingAndAfterARestart() = runBlocking {
        DriveUploadStore(context).use { store ->
            val sched = scheduler(store, pending = { false })
            finishMedia(sched)
            until("json") { sched.post()?.state == DriveJobState.DONE }
            // The scheduler shows the result before it has stored it.
            sched.awaitActorIdle()
            store.upsertJob(sched.post()!!.copy(state = DriveJobState.QUEUED))
            // The new process does not know what the task waited for.
            val restarted = scheduler(store)
            restarted.restoreFromStore()
            until("restored json") { restarted.post()?.state == DriveJobState.DONE }
            assertEquals(2, built.size)
        }
    }

    @Test
    fun thumbnailFinishedDuringTheUploadIsNotLost() = runBlocking {
        DriveUploadStore(context).use { store ->
            thumbs = 3
            val sched = scheduler(store, holdMs = 50L)
            beforeUploadEnds = {
                beforeUploadEnds = null
                thumbs = 4
                assertFalse(sched.enqueuePostJson("xhs", "p", "cloud_thumb"))
            }
            finishMedia(sched)
            until("second json") { built.size == 2 && sched.post()?.state == DriveJobState.DONE }
            assertEquals("""{"schema":1,"thumbs":4}""", built.last())
        }
    }

    @Test
    fun missingThumbnailsAreCountedUntilUploadedOrImpossible() = runBlocking {
        DriveUploadStore(context).use { store ->
            val job = media(1)
            store.upsertJob(job)
            var present = true
            val thumbnails = DriveCloudThumbnails(
                context, store, DriveApiClient(apiBaseUrl = server.url("/")), token, Network(true),
                { "account" }, { false },
                resolveLocal = {
                    PresentMediaInfo(Uri.parse("content://media/none"), 1L, "image/jpeg", "a.jpg").takeIf { present }
                },
            )
            assertTrue(thumbnails.pending(listOf(job)))
            assertFalse(thumbnails.pending(listOf(job.copy(role = "xmp"))))
            present = false
            assertFalse(thumbnails.pending(listOf(job)))
            present = true
            context.getSharedPreferences("drive_cloud_thumbnails", Context.MODE_PRIVATE)
                .edit().putString("account/${job.assetId}/d1", "thumb").commit()
            assertFalse(thumbnails.pending(listOf(job)))
        }
    }

    @Test
    fun waitingUploadsRestartOnlyWhenTheNetworkFits() = runBlocking {
        DriveUploadStore(context).use { store ->
            val network = Network(false)
            val sched = scheduler(store, network)
            assertFalse(sched.resumeWaiting())
            sched.enqueue(listOf(media(1, DriveJobState.QUEUED)))
            until("waiting") { sched.hasWaiting() }
            assertFalse(sched.isBusy())
            assertFalse(sched.resumeWaiting())
            network.wifi = true
            sched.pauseQueue("needs_reauth")
            sched.awaitActorIdle()
            assertFalse(sched.resumeWaiting())
            sched.resumeQueue()
            sched.awaitActorIdle()
            assertTrue(sched.resumeWaiting())
            until("started") { sched.jobs["xhs:p#1:main"]?.reason == "source_missing" }
            assertFalse(sched.resumeWaiting())
        }
    }

    private fun jobs(): List<WorkInfo> =
        WorkManager.getInstance(context).getWorkInfosForUniqueWork(DriveWaitingUploads.WORK).get(10, TimeUnit.SECONDS)
            .filter { !it.state.isFinished }

    @Test
    fun oneJobCoversAllWaitingUploadsAndFollowsTheSetting() {
        DriveWaitingUploads.request(context, wifi = true)
        val first = jobs().single()
        assertEquals(NetworkType.UNMETERED, first.constraints.requiredNetworkType)
        DriveWaitingUploads.request(context, wifi = true)
        assertEquals(first.id, jobs().single().id)
        DriveWaitingUploads.request(context, wifi = false)
        assertEquals(NetworkType.CONNECTED, jobs().single().constraints.requiredNetworkType)
    }

    /**
     * The phone log of build 203: the process restarts with a waiting upload,
     * no download starts, so TransferService never runs, and Wi-Fi comes back.
     */
    @Test
    fun wifiRestartsAnUploadThoughTheServiceNeverRan() {
        val network = AndroidNetworkCapabilityChecker(context).apply {
            simulatedValidated = true
            simulatedUnmetered = false
        }
        TransferService.sharedNetworkChecker = network
        DriveUploadStore(context).use { it.upsertJob(media(1, DriveJobState.WAITING_WIFI)) }
        val sched = DriveUploadChannels.getOrCreateScheduler(context)
        until("waiting") { sched.hasWaiting() }
        until("job") { jobs().size == 1 }
        assertEquals(NetworkType.UNMETERED, jobs().single().constraints.requiredNetworkType)
        assertEquals(null, TransferService.instance)

        network.simulatedUnmetered = true
        // The system runs the job; its own constraint tracking needs a device.
        assertEquals(WorkInfo.State.SUCCEEDED, runJob())
        // Started: the file is not in this test's gallery.
        assertEquals("source_missing", sched.jobs["xhs:p#1:main"]?.reason)
    }

    @Test
    fun jobStaysWhileWifiIsStillMissing() {
        TransferService.sharedNetworkChecker = AndroidNetworkCapabilityChecker(context).apply {
            simulatedValidated = true
            simulatedUnmetered = false
        }
        DriveUploadStore(context).use { it.upsertJob(media(1, DriveJobState.WAITING_WIFI)) }
        val sched = DriveUploadChannels.getOrCreateScheduler(context)
        until("waiting") { sched.hasWaiting() }
        assertEquals(WorkInfo.State.ENQUEUED, runJob())
        assertTrue(sched.hasWaiting())
    }

    @Test
    fun returningToTheAppRestartsWaitingUploads() {
        val network = AndroidNetworkCapabilityChecker(context).apply {
            simulatedValidated = true
            simulatedUnmetered = false
        }
        TransferService.sharedNetworkChecker = network
        assertFalse(DriveWaitingUploads.resume(context, "foreground"))
        DriveUploadStore(context).use { it.upsertJob(media(1, DriveJobState.WAITING_WIFI)) }
        val sched = DriveUploadChannels.getOrCreateScheduler(context)
        until("waiting") { sched.hasWaiting() }
        assertFalse(DriveWaitingUploads.resume(context, "foreground"))
        network.simulatedUnmetered = true
        assertTrue(DriveWaitingUploads.resume(context, "foreground"))
        until("started") { sched.jobs["xhs:p#1:main"]?.reason == "source_missing" }
    }

    private fun runJob(): WorkInfo.State {
        val request = OneTimeWorkRequest.Builder(DriveWaitingWorker::class.java).build()
        val manager = WorkManager.getInstance(context)
        manager.enqueue(request).result.get(10, TimeUnit.SECONDS)
        val end = System.currentTimeMillis() + 10_000
        while (System.currentTimeMillis() < end) {
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            val info = manager.getWorkInfoById(request.id).get(10, TimeUnit.SECONDS)!!
            if (info.state.isFinished || info.state == WorkInfo.State.ENQUEUED && info.runAttemptCount > 0) return info.state
            Thread.sleep(20)
        }
        error("work did not run")
    }
}
