package com.james.easysave.drive

import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream

/**
 * P1-4 reconciliation unit tests (MockWebServer).
 *
 * Covers: full baseline, incremental delete, trashed, size change, expired page
 * token -> re-baseline, 6h throttle, and the present-vs-absent requeue matrix.
 */
class DriveChangesReconcilerTest {

    private class InMemoryJobStore : DriveJobStore {
        val map = LinkedHashMap<String, DriveUploadJob>()
        @Synchronized
        override fun upsertJob(job: DriveUploadJob) {
            map[job.assetId] = job
        }

        @Synchronized
        override fun getJob(assetId: String): DriveUploadJob? = map[assetId]

        @Synchronized
        override fun getAllJobs(): List<DriveUploadJob> = map.values.toList()

        @Synchronized
        override fun deleteJob(assetId: String) {
            map.remove(assetId)
        }

        override fun clearCompletedJobs(): Int = 0
        override fun clearAllJobs() {
            map.clear()
        }
    }

    private class RecordingSink(private val store: InMemoryJobStore) : ReconcileJobSink {
        var kicks = 0
        val marks = mutableListOf<Pair<String, DriveJobState>>()

        override fun markJobState(
            assetId: String,
            state: DriveJobState,
            reason: String?,
            driveFileId: String?,
        ): DriveUploadJob? {
            marks.add(assetId to state)
            val cur = store.getJob(assetId) ?: return null
            val next = cur.copy(state = state, reason = reason, driveFileId = driveFileId)
            store.upsertJob(next)
            return next
        }

        override fun kick() {
            kicks++
        }
    }

    private class InMemoryPrefs : ReconcilePrefs {
        val map = HashMap<String, Any>()
        override fun getString(key: String): String? = map[key] as? String
        override fun getLong(key: String, defValue: Long): Long = (map[key] as? Long) ?: defValue
        override fun putString(key: String, value: String?) {
            if (value == null) map.remove(key) else map[key] = value
        }

        override fun putLong(key: String, value: Long) {
            map[key] = value
        }
    }

    private class DummySource : DriveUploadSource {
        override val totalSize: Long = 100L
        override fun openInputStream(offset: Long): InputStream = ByteArrayInputStream(ByteArray(0))
    }

    private lateinit var server: MockWebServer
    private lateinit var jobStore: InMemoryJobStore
    private lateinit var sink: RecordingSink
    private lateinit var prefs: InMemoryPrefs
    private var clock = 1_000_000L
    private var autoBackup = true
    private val localPresent = mutableSetOf<String>()

    private val tokenProvider = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "tok_1"
        override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
    }

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        jobStore = InMemoryJobStore()
        sink = RecordingSink(jobStore)
        prefs = InMemoryPrefs()
        clock = 1_000_000L
        autoBackup = true
        localPresent.clear()
    }

    @After
    fun tearDown() {
        try {
            server.close()
        } catch (_: Throwable) {
        }
    }

    private fun api(): DriveApiClient = DriveApiClient(
        apiBaseUrl = server.url("/"),
        uploadBaseUrl = server.url("/upload"),
        chunkSizeBytes = 1024L,
    )

    private fun reconciler(): DriveChangesReconciler = DriveChangesReconciler(
        api = api(),
        tokenProvider = tokenProvider,
        jobStore = jobStore,
        scheduler = sink,
        mediaResolver = { mediaId ->
            if (localPresent.contains(mediaId)) {
                ResolvedDriveSource(DummySource(), 100L, "image/jpeg", "a.jpg")
            } else {
                null
            }
        },
        prefs = prefs,
        autoBackup = { autoBackup },
        nowMs = { clock },
    )

    private fun seedJob(
        assetId: String,
        mediaId: String,
        state: DriveJobState = DriveJobState.DONE,
        expectedSize: Long = 100L,
    ) {
        jobStore.upsertJob(
            DriveUploadJob(
                assetId = assetId,
                mediaId = mediaId,
                platform = "xhs",
                postId = "p1",
                itemIndex = 1,
                role = "main",
                fileName = "a.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = expectedSize,
                state = state,
                driveFileId = if (state == DriveJobState.DONE) "drv_$assetId" else null,
            ),
        )
    }

    private fun enqueueBaseline(filesJson: String, startToken: String = "tok_new") {
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[$filesJson]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"startPageToken":"$startToken"}""").build())
    }

    @Test
    fun `baseline detect deleted file and requeue when local present with auto backup`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        localPresent.add("101")
        // Drive baseline is empty -> file deleted from Drive.
        enqueueBaseline(filesJson = "")

        val res = reconciler().reconcile(force = true)

        assertEquals("baseline", res.mode)
        assertEquals(1, res.checked)
        assertEquals(1, res.missing)
        assertEquals(1, res.requeued)
        assertEquals(DriveJobState.QUEUED, jobStore.getJob("xhs:p1#1:main")?.state)
        assertEquals("tok_new", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
        assertTrue(sink.kicks >= 1)
    }

    @Test
    fun `baseline when local absent only marks cloud_missing without requeue`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        // localPresent empty -> local file no longer on device.
        enqueueBaseline(filesJson = "")

        val res = reconciler().reconcile(force = true)

        assertEquals(1, res.missing)
        assertEquals(0, res.requeued)
        val job = jobStore.getJob("xhs:p1#1:main")
        assertEquals(DriveJobState.CLOUD_MISSING, job?.state)
        assertEquals("cloud_missing", job?.reason)
        assertNull(job?.driveFileId)
        assertEquals(0, sink.kicks)
    }

    @Test
    fun `incremental changes detects trashed file and requeues when present`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        localPresent.add("101")
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"file":{"id":"drv1","appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},"size":"100","trashed":true}}],"newStartPageToken":"tok_1"}""",
                )
                .build(),
        )

        val res = reconciler().reconcile(force = false)

        assertEquals("changes", res.mode)
        assertEquals(1, res.missing)
        assertEquals(1, res.requeued)
        assertEquals(DriveJobState.QUEUED, jobStore.getJob("xhs:p1#1:main")?.state)
        assertEquals("tok_1", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
    }

    @Test
    fun `incremental changes trashed with local absent only marks cloud_missing`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"file":{"id":"drv1","appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},"size":"100","trashed":true}}],"newStartPageToken":"tok_1"}""",
                )
                .build(),
        )

        val res = reconciler().reconcile(force = false)

        assertEquals(1, res.missing)
        assertEquals(0, res.requeued)
        assertEquals(DriveJobState.CLOUD_MISSING, jobStore.getJob("xhs:p1#1:main")?.state)
    }

    @Test
    fun `baseline size change flips file to missing`() = runBlocking {
        seedJob("xhs:p1#1:main", "101", expectedSize = 100L)
        localPresent.add("101")
        // Remote file present but size differs (200 vs 100).
        enqueueBaseline(
            filesJson =
            """{"id":"drv1","appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},"size":"200","trashed":false}""",
        )

        val res = reconciler().reconcile(force = true)

        assertEquals(1, res.missing)
        assertEquals(1, res.requeued)
        assertEquals(DriveJobState.QUEUED, jobStore.getJob("xhs:p1#1:main")?.state)
    }

    @Test
    fun `baseline unchanged remote file stays done`() = runBlocking {
        seedJob("xhs:p1#1:main", "101", expectedSize = 100L)
        localPresent.add("101")
        enqueueBaseline(
            filesJson =
            """{"id":"drv1","appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},"size":"100","trashed":false}""",
        )

        val res = reconciler().reconcile(force = true)

        assertEquals(0, res.missing)
        assertEquals(0, res.requeued)
        assertEquals(DriveJobState.DONE, jobStore.getJob("xhs:p1#1:main")?.state)
    }

    @Test
    fun `expired page token falls back to a fresh baseline`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        localPresent.add("101")
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "stale")
        // changes.list returns 410 (invalid page token) -> re-baseline.
        server.enqueue(MockResponse.Builder().code(410).body("""{"error":{"code":410}}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"startPageToken":"tok_rebuilt"}""").build())

        val res = reconciler().reconcile(force = false)

        assertEquals("baseline", res.mode)
        assertEquals(1, res.missing)
        assertEquals("tok_rebuilt", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
    }

    @Test
    fun `6h throttle skips within interval and runs again after it`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        localPresent.add("101")
        // First pass seeds the throttle timestamp + page token.
        enqueueBaseline(filesJson = "")
        val first = reconciler().reconcile(force = false)
        assertEquals("baseline", first.mode)
        val requestsAfterFirst = server.requestCount

        // Same clock, not forced -> throttled, no HTTP traffic.
        clock += DriveChangesReconciler.MIN_INTERVAL_MS - 1
        val throttled = reconciler().reconcile(force = false)
        assertEquals("skipped", throttled.mode)
        assertEquals(0, throttled.checked)
        assertEquals(requestsAfterFirst, server.requestCount)

        // Past the interval -> runs again (changes.list now, since a token exists).
        clock += 2
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"changes":[],"newStartPageToken":"tok_2"}""")
                .build(),
        )
        val resumed = reconciler().reconcile(force = false)
        assertEquals("changes", resumed.mode)
        assertTrue(server.requestCount > requestsAfterFirst)
    }

    @Test
    fun `no candidates means nothing checked but baseline token still seeded`() = runBlocking {
        // No jobs in store at all.
        enqueueBaseline(filesJson = "")
        val res = reconciler().reconcile(force = true)
        assertEquals(0, res.checked)
        assertEquals(0, res.missing)
        assertEquals("tok_new", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
    }
}
