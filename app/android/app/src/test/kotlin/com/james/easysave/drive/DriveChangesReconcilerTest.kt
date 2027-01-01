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
        val adopted = mutableListOf<DriveUploadJob>()

        override fun markJobState(
            assetId: String,
            state: DriveJobState,
            reason: String?,
            driveFileId: String?,
            sessionUri: String?,
        ): DriveUploadJob? {
            marks.add(assetId to state)
            val cur = store.getJob(assetId) ?: return null
            val next = cur.copy(state = state, reason = reason, driveFileId = driveFileId, sessionUri = sessionUri)
            store.upsertJob(next)
            return next
        }

        override fun registerAdopted(job: DriveUploadJob): Boolean {
            if (store.getJob(job.assetId) != null) return false
            adopted.add(job)
            store.upsertJob(job)
            return true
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
    private val historyFiles = LinkedHashMap<String, LocalMediaFacts>()
    /** Posts known to the (history) catalog, used for the orphan reason split. */
    private val knownPosts = mutableSetOf<String>()
    private val postJsonQueued = mutableListOf<Pair<List<Pair<String, String>>, String>>()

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
        historyFiles.clear()
        knownPosts.clear()
        postJsonQueued.clear()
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
        localFacts = { platform, postId, itemIndex, role ->
            LocalMediaLookup(
                facts = historyFiles["$platform|$postId|$itemIndex|$role"],
                postKnown = knownPosts.contains("$platform|$postId"),
            )
        },
        postJsonEnqueue = { posts, reason ->
            postJsonQueued.add(posts to reason)
            posts.size
        },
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
        server.enqueue(MockResponse.Builder().code(200).body("""{"startPageToken":"$startToken"}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[$filesJson]}""").build())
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
    fun `incremental parent change keeps a tracked file backed up`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"removed":false,"file":{"id":"drv1","parents":["platform-folder"],"appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},"size":"100","trashed":false}}],"newStartPageToken":"tok_1"}""",
                )
                .build(),
        )

        val result = reconciler().reconcile(force = false)

        assertEquals(0, result.missing)
        assertEquals(0, result.requeued)
        assertEquals(DriveJobState.DONE, jobStore.getJob("xhs:p1#1:main")?.state)
        assertEquals("tok_1", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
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
    fun `baseline size change marks the file as different and never queues it`() = runBlocking {
        seedJob("xhs:p1#1:main", "101", expectedSize = 100L)
        localPresent.add("101")
        // Remote file present but size differs (200 vs 100).
        enqueueBaseline(
            filesJson =
            """{"id":"drv1","appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},"size":"200","trashed":false}""",
        )

        val res = reconciler().reconcile(force = true)

        assertEquals(0, res.missing)
        assertEquals(0, res.requeued)
        assertEquals(0, sink.kicks)
        val job = jobStore.getJob("xhs:p1#1:main")!!
        assertEquals(DriveJobState.SKIPPED, job.state)
        assertEquals("local_smaller", job.reason)
        assertEquals("drv1", job.driveFileId)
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
        server.enqueue(MockResponse.Builder().code(200).body("""{"startPageToken":"tok_rebuilt"}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())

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

    // ---- build 110: Drive -> local baseline adoption ----

    private fun mediaJson(
        assetId: String,
        fileId: String = "drv_$assetId",
        size: Long = 100L,
        md5: String = "md5_drive",
        trashed: Boolean = false,
        kind: String = "media",
    ): String {
        val platform = assetId.substringBefore(':')
        val postId = assetId.substringAfter(':').substringBefore('#')
        val itemIndex = assetId.substringAfter('#').substringBefore(':')
        val role = assetId.substringAfterLast(':')
        return """{"id":"$fileId","appProperties":{"assetId":"$assetId","kind":"$kind",""" +
            """"platform":"$platform","postId":"$postId","itemIndex":"$itemIndex","role":"$role"},""" +
            """"size":"$size","md5Checksum":"$md5","trashed":$trashed}"""
    }

    private fun rememberHistory(
        assetId: String,
        mediaId: String = "101",
        size: Long = 100L,
        md5: String = "md5_local",
    ) {
        val platform = assetId.substringBefore(':')
        val postId = assetId.substringAfter(':').substringBefore('#')
        val itemIndex = assetId.substringAfter('#').substringBefore(':')
        val role = assetId.substringAfterLast(':')
        knownPosts.add("$platform|$postId")
        historyFiles["$platform|$postId|$itemIndex|$role"] = LocalMediaFacts(
            mediaId = mediaId,
            size = size,
            md5 = md5,
            fileName = "${postId}_$itemIndex.jpg",
            mimeType = if (role == "xmp") "application/rdf+xml" else "image/jpeg",
            downloadedAt = 1_700_000_000_000L,
        )
    }

    @Test
    fun `baseline adopts drive only files and compares them before they count as done`() = runBlocking {
        // build 106 "清除已完成" deleted the local done rows: drive_upload.db is empty.
        rememberHistory("xhs:p1#1:main", mediaId = "101")
        rememberHistory("xhs:p1#2:main", mediaId = "102")
        localPresent.add("101")
        localPresent.add("102")
        enqueueBaseline(
            filesJson = mediaJson("xhs:p1#1:main", fileId = "drv_1", md5 = "md5_one") + "," +
                mediaJson("xhs:p1#2:main", fileId = "drv_2", md5 = "md5_two"),
        )

        val res = reconciler().reconcile(force = true)

        assertEquals("baseline", res.mode)
        assertEquals(0, res.checked) // nothing tracked locally before adoption
        assertEquals(2, res.driveListed)
        assertEquals(2, res.adopted)
        assertEquals(0, res.orphan)
        assertEquals(0, res.missing)
        assertEquals(0, res.requeued)

        val adopted = jobStore.getJob("xhs:p1#1:main")
        // The file on the phone has the same size, but its MD5 is still to be read.
        assertEquals(DriveJobState.SKIPPED, adopted?.state)
        assertEquals("pending_check", adopted?.reason)
        assertEquals("drv_1", adopted?.driveFileId)
        assertEquals("md5_one", adopted?.md5)
        assertEquals(100L, adopted?.expectedSize)
        assertTrue(adopted?.queueHidden == true)
        assertEquals("101", adopted?.mediaId)
        assertEquals("media", adopted?.kind)

        // Nothing is re-uploaded; only the posts JSON is re-queued once.
        assertEquals(1, postJsonQueued.size)
        assertEquals("backfill", postJsonQueued.single().second)
        assertEquals(listOf("xhs" to "p1"), postJsonQueued.single().first)
        assertEquals(0, sink.marks.size)
    }

    @Test
    fun `baseline counts drive files with no history as orphan and registers nothing`() = runBlocking {
        enqueueBaseline(filesJson = mediaJson("xhs:p9#1:main", fileId = "drv_orphan"))

        val res = reconciler().reconcile(force = true)

        assertEquals(1, res.driveListed)
        assertEquals(0, res.adopted)
        assertEquals(1, res.orphan)
        assertNull(jobStore.getJob("xhs:p9#1:main"))
        assertEquals(0, sink.adopted.size)
        assertTrue(postJsonQueued.isEmpty())
    }

    @Test
    fun `baseline splits orphan reasons into no_post no_item and bad_asset_id`() = runBlocking {
        // p8 exists in the catalog with item 1; the Drive file claims item 2.
        rememberHistory("xhs:p8#1:main", mediaId = "801")
        enqueueBaseline(
            filesJson = mediaJson("xhs:p9#1:main", fileId = "drv_no_post") + "," +
                mediaJson("xhs:p8#2:main", fileId = "drv_no_item") + "," +
                // No platform/postId props and an assetId without ':' -> unusable.
                """{"id":"drv_bad","appProperties":{"assetId":"unparseable","kind":"media"},"size":"100","trashed":false}""",
        )

        val res = reconciler().reconcile(force = true)

        assertEquals(3, res.orphan)
        assertEquals(1, res.orphanNoPost)
        assertEquals(1, res.orphanNoItem)
        assertEquals(1, res.orphanBadAssetId)
        assertEquals(0, res.adopted)
        assertTrue(jobStore.getAllJobs().isEmpty())
        assertTrue(sink.adopted.isEmpty())
        assertTrue(postJsonQueued.isEmpty())
    }

    @Test
    fun `baseline adopts an old post whose transfer rows are long gone via the history catalog`() = runBlocking {
        // The build 110 miss: p2 was downloaded before transfer.db covered it
        // (or its rows were cleaned); only the history catalog still knows it.
        // No localPresent entry — the album copy may be gone too; adoption must
        // not depend on the file still being on the device.
        rememberHistory("xhs:p2#1:main", mediaId = "201", size = 100L, md5 = "md5_local")
        enqueueBaseline(filesJson = mediaJson("xhs:p2#1:main", fileId = "drv_old", md5 = "md5_old"))

        val res = reconciler().reconcile(force = true)

        assertEquals(1, res.driveListed)
        assertEquals(1, res.adopted)
        assertEquals(0, res.orphan)
        val adopted = jobStore.getJob("xhs:p2#1:main")
        assertEquals(DriveJobState.DONE, adopted?.state)
        assertEquals("drv_old", adopted?.driveFileId)
        assertEquals("md5_old", adopted?.md5)
        assertEquals("201", adopted?.mediaId)
        assertTrue(adopted?.queueHidden == true)
        // The posts JSON backfill covers the recovered post.
        assertEquals(1, postJsonQueued.size)
        assertEquals(listOf("xhs" to "p2"), postJsonQueued.single().first)
    }

    @Test
    fun `baseline skips adoption when a done record already exists`() = runBlocking {
        seedJob("xhs:p1#1:main", "101")
        localPresent.add("101")
        rememberHistory("xhs:p1#1:main")
        enqueueBaseline(filesJson = mediaJson("xhs:p1#1:main", fileId = "drv_1"))

        val res = reconciler().reconcile(force = true)

        assertEquals(0, res.adopted)
        assertEquals(0, res.orphan)
        assertEquals(1, res.driveListed)
        assertEquals(0, sink.adopted.size)
        assertEquals(DriveJobState.DONE, jobStore.getJob("xhs:p1#1:main")?.state)
    }

    @Test
    fun `upgrade epoch forces one full baseline regardless of the 6h throttle then reuses changes`() =
        runBlocking {
            seedJob("xhs:p1#1:main", "101")
            localPresent.add("101")
            rememberHistory("xhs:p1#1:main")
            // Pretend a recent reconcile already ran (throttle would skip).
            prefs.putLong(DriveChangesReconciler.PREF_LAST_MS, clock)
            prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_old")
            prefs.putLong(DriveChangesReconciler.PREF_EPOCH, 1L)
            enqueueBaseline(filesJson = mediaJson("xhs:p1#1:main", fileId = "drv_1"))

            val first = reconciler().reconcile(force = false)

            assertEquals("baseline", first.mode)
            assertEquals(1, first.driveListed)
            assertEquals(DriveChangesReconciler.RECONCILE_EPOCH, prefs.getLong(DriveChangesReconciler.PREF_EPOCH, 0L))
            assertEquals("tok_new", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))

            // Second pass later in the same window is throttled again.
            clock += 1_000L
            val second = reconciler().reconcile(force = false)
            assertEquals("skipped", second.mode)
        }

    @Test
    fun `changes removed without a file object marks the job missing via stored drive file id`() =
        runBlocking {
            seedJob("xhs:p1#1:main", "101")
            localPresent.add("101")
            prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
            prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
            // Emptying the trash sends only {fileId, removed:true} — no `file`.
            server.enqueue(
                MockResponse.Builder()
                    .code(200)
                    .body(
                        """{"changes":[{"removed":true,"fileId":"drv_xhs:p1#1:main"}],"newStartPageToken":"tok_1"}""",
                    )
                    .build(),
            )

            val res = reconciler().reconcile(force = false)

            assertEquals("changes", res.mode)
            assertEquals(1, res.missing)
            assertEquals(1, res.requeued)
            assertEquals(DriveJobState.QUEUED, jobStore.getJob("xhs:p1#1:main")?.state)
        }

    @Test
    fun `changes restore from trash flips cloud_missing back to done`() = runBlocking {
        seedJob("xhs:p1#1:main", "101", state = DriveJobState.CLOUD_MISSING)
        // The recorded MD5 is the one of the file on Drive.
        jobStore.upsertJob(jobStore.getJob("xhs:p1#1:main")!!.copy(md5 = "md5_drive"))
        prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"file":""" + mediaJson("xhs:p1#1:main", fileId = "drv_1", trashed = false) +
                        """}],"newStartPageToken":"tok_1"}""",
                )
                .build(),
        )

        val res = reconciler().reconcile(force = false)

        assertEquals(0, res.missing)
        assertEquals(DriveJobState.DONE, jobStore.getJob("xhs:p1#1:main")?.state)
        assertEquals("drv_1", jobStore.getJob("xhs:p1#1:main")?.driveFileId)
    }

    @Test
    fun `changes trashed file with no local job is ignored and counted`() = runBlocking {
        prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"file":""" + mediaJson("xhs:p7#1:main", fileId = "drv_unknown", trashed = true) +
                        """}],"newStartPageToken":"tok_1"}""",
                )
                .build(),
        )

        val res = reconciler().reconcile(force = false)

        assertEquals(0, res.missing)
        assertEquals(0, res.requeued)
        assertEquals("tok_1", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
    }

    @Test
    fun `baseline missing file with localDeletedAt stays cloud missing`() = runBlocking {
        jobStore.upsertJob(
            DriveUploadJob(
                assetId = "xhs:pdel#1:main",
                mediaId = "101",
                platform = "xhs",
                postId = "pdel",
                itemIndex = 1,
                role = "main",
                fileName = "1.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 100L,
                state = DriveJobState.DONE,
                driveFileId = "drv_gone",
                localDeletedAt = 1_700_000_100_000L,
            ),
        )
        enqueueBaseline(filesJson = "")

        val res = reconciler().reconcile(force = true)

        assertEquals("baseline", res.mode)
        assertEquals(0, res.requeued)
        val job = jobStore.getJob("xhs:pdel#1:main")
        assertEquals(DriveJobState.CLOUD_MISSING, job?.state)
        assertEquals("local_deleted_cloud_missing", job?.reason)
    }

    @Test
    fun `changes missing file detected as locally deleted remains cloud missing`() = runBlocking {
        jobStore.upsertJob(
            DriveUploadJob(
                assetId = "xhs:pdel2#1:main",
                mediaId = "102",
                platform = "xhs",
                postId = "pdel2",
                itemIndex = 1,
                role = "main",
                fileName = "2.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 100L,
                state = DriveJobState.DONE,
                driveFileId = "drv_xhs:pdel2#1:main",
            ),
        )
        prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"removed":true,"fileId":"drv_xhs:pdel2#1:main"}],"newStartPageToken":"tok_1"}""",
                )
                .build(),
        )

        val r = DriveChangesReconciler(
            api = api(),
            tokenProvider = tokenProvider,
            jobStore = jobStore,
            scheduler = sink,
            mediaResolver = { null },
            prefs = prefs,
            autoBackup = { true },
            nowMs = { clock },
            isLocalDeleted = { it.postId == "pdel2" },
        )
        val res = r.reconcile(force = false)

        assertEquals(0, res.requeued)
        val job = jobStore.getJob("xhs:pdel2#1:main")
        assertEquals(DriveJobState.CLOUD_MISSING, job?.state)
    }

    @Test
    fun `freed cloudOnly file with DONE state stays DONE when present on Drive and does not requeue`() = runBlocking {
        jobStore.upsertJob(
            DriveUploadJob(
                assetId = "xhs:pfreed#1:main",
                mediaId = "",
                platform = "xhs",
                postId = "pfreed",
                itemIndex = 1,
                role = "main",
                fileName = "freed.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 4096L,
                state = DriveJobState.DONE,
                driveFileId = "drv_freed",
            ),
        )
        enqueueBaseline(
            filesJson = """{"id":"drv_freed","name":"freed.jpg","size":"4096","md5Checksum":"abc","trashed":false,"appProperties":{"kind":"media","assetId":"xhs:pfreed#1:main","platform":"xhs","postId":"pfreed","itemIndex":"1","role":"main"}}""",
        )

        val r = DriveChangesReconciler(
            api = api(),
            tokenProvider = tokenProvider,
            jobStore = jobStore,
            scheduler = sink,
            mediaResolver = { null },
            prefs = prefs,
            autoBackup = { true },
            nowMs = { clock },
        )
        val res = r.reconcile(force = true)

        assertEquals(0, res.missing)
        assertEquals(0, res.requeued)
        val job = jobStore.getJob("xhs:pfreed#1:main")
        assertEquals(DriveJobState.DONE, job?.state)
        assertEquals("drv_freed", job?.driveFileId)
    }
}
