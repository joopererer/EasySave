package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.util.concurrent.atomic.AtomicInteger

/** Retrying all failed uploads takes the failed ones only (build 221). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveRetryFailed221Test {
    private val server = MockWebServer()
    private val requests = AtomicInteger()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private val local = HashMap<String, ByteArray>()
    private lateinit var store: DriveUploadStore

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                requests.incrementAndGet()
                return MockResponse(body = """{"files":[]}""")
            }
        }
        server.start()
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "retry221_${System.nanoTime()}.db")
    }

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        store.close()
        server.close()
    }

    private fun asset(index: Int) = "xhs:p1#$index:main"

    private fun seed(index: Int, state: DriveJobState, reason: String?, onPhone: Boolean) {
        if (onPhone) local["$index"] = ByteArray(100) { 1 }
        store.upsertJob(
            DriveUploadJob(
                asset(index), "$index", "xhs", "p1", index, "main", "$index.jpg", "image/jpeg", 1L, 100,
                state = state, reason = reason, md5 = "m$index", driveFileId = "drv$index",
            ),
        )
    }

    /** Reads the seeded jobs, like the app after a start. */
    private fun scheduler() = DriveUploadScheduler(
        jobStore = store,
        folderCache = store,
        apiClient = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload")),
        tokenProvider = tokens,
        mediaResolver = { id ->
            local[id]?.let { bytes ->
                ResolvedDriveSource(
                    object : DriveUploadSource {
                        override val totalSize = bytes.size.toLong()
                        override fun openInputStream(offset: Long) =
                            ByteArrayInputStream(bytes, offset.toInt(), bytes.size - offset.toInt())
                    },
                    bytes.size.toLong(), "image/jpeg", "a.jpg",
                )
            }
        },
        networkChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
        },
        scope = scope,
    ).also { assertEquals("the stored jobs are loaded", store.getAllJobs().size, it.snapshot().size) }

    private fun DriveUploadScheduler.held(index: Int) = snapshot().single { it.assetId == asset(index) }

    /** What the scheduler holds and what a restart reads are both as before. */
    private fun assertUntouched(reasons: List<String>, onPhone: Boolean) = runBlocking {
        reasons.forEachIndexed { i, reason -> seed(i + 1, DriveJobState.SKIPPED, reason, onPhone) }
        val before = reasons.indices.map { store.getJob(asset(it + 1))!! }
        val scheduler = scheduler()

        scheduler.retryAllFailed()
        scheduler.awaitActorIdle()

        assertEquals(before, reasons.indices.map { store.getJob(asset(it + 1))!! })
        assertEquals(before, reasons.indices.map { scheduler.held(it + 1) })
        assertEquals("nothing is asked of Drive", 0, requests.get())
    }

    private val differing =
        listOf(DriveUploadJob.LOCAL_SMALLER, DriveUploadJob.LOCAL_LARGER, DriveUploadJob.LOCAL_MD5)

    @Test
    fun `files that differ stay as they are while they are on the phone`() = assertUntouched(differing, onPhone = true)

    @Test
    fun `files that differ keep their mark and link when they left the phone`() =
        assertUntouched(differing, onPhone = false)

    @Test
    fun `a file whose content is unknown stays as it is`() {
        assertUntouched(listOf(DriveUploadJob.UNVERIFIED), onPhone = false)
    }

    @Test
    fun `a file that is not on the phone stays skipped`() {
        assertUntouched(listOf("source_missing"), onPhone = false)
    }

    @Test
    fun `only the failed file of a mixed queue is queued again`() = runBlocking {
        seed(1, DriveJobState.FAILED, "HTTP 500", onPhone = true)
        seed(2, DriveJobState.SKIPPED, DriveUploadJob.LOCAL_SMALLER, onPhone = true)
        seed(3, DriveJobState.SKIPPED, DriveUploadJob.UNVERIFIED, onPhone = true)
        seed(4, DriveJobState.SKIPPED, "source_missing", onPhone = false)
        val scheduler = scheduler()
        // A queued file stays queued, so the choice is visible.
        scheduler.pauseQueue("user")

        scheduler.retryAllFailed()
        scheduler.awaitActorIdle()

        assertEquals(DriveJobState.QUEUED, scheduler.held(1).state)
        assertEquals(null, scheduler.held(1).reason)
        for ((index, reason) in listOf(2 to DriveUploadJob.LOCAL_SMALLER, 3 to DriveUploadJob.UNVERIFIED, 4 to "source_missing")) {
            assertEquals(DriveJobState.SKIPPED, scheduler.held(index).state)
            assertEquals(reason, scheduler.held(index).reason)
            assertEquals("drv$index", store.getJob(asset(index))!!.driveFileId)
        }
        assertEquals(0, requests.get())
    }
}
