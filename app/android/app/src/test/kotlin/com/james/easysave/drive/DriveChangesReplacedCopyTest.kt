package com.james.easysave.drive

import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream

/** Changes about the former file of an asset do not queue its new file again (build 210). */
class DriveChangesReplacedCopyTest {
    private val asset = "xhs:p1#1:main"
    private val server = MockWebServer()
    private val jobs = LinkedHashMap<String, DriveUploadJob>()
    private val marks = mutableListOf<DriveJobState>()
    private val postJson = mutableListOf<String>()

    private val store = object : DriveJobStore {
        override fun upsertJob(job: DriveUploadJob) { jobs[job.assetId] = job }
        override fun getJob(assetId: String) = jobs[assetId]
        override fun getAllJobs() = jobs.values.toList()
        override fun deleteJob(assetId: String) { jobs.remove(assetId) }
        override fun clearCompletedJobs() = 0
        override fun clearAllJobs() = jobs.clear()
    }

    private val sink = object : ReconcileJobSink {
        override fun markJobState(
            assetId: String, state: DriveJobState, reason: String?, driveFileId: String?, sessionUri: String?,
        ): DriveUploadJob? {
            marks.add(state)
            val next = jobs.getValue(assetId).copy(state = state, reason = reason, driveFileId = driveFileId)
            jobs[assetId] = next
            return next
        }

        override fun registerAdopted(job: DriveUploadJob) = false
        override fun kick() = Unit
    }

    private val prefs = object : ReconcilePrefs {
        val map = HashMap<String, Any?>()
        override fun getString(key: String) = map[key] as? String
        override fun getLong(key: String, defValue: Long) = map[key] as? Long ?: defValue
        override fun putString(key: String, value: String?) { map[key] = value }
        override fun putLong(key: String, value: Long) { map[key] = value }
    }

    @Before
    fun setUp() {
        server.start()
        jobs[asset] = DriveUploadJob(
            assetId = asset, mediaId = "1", platform = "xhs", postId = "p1", itemIndex = 1, role = "main",
            fileName = "a.jpg", mimeType = "image/jpeg", downloadedAt = 1L, expectedSize = 100L,
            state = DriveJobState.DONE, driveFileId = "new",
        )
    }

    @After
    fun tearDown() = server.close()

    private fun deleted(state: DriveJobState = DriveJobState.DONE) {
        val id = "delete:$asset"
        jobs[id] = jobs.getValue(asset).copy(
            assetId = id, mediaId = asset, role = "delete", kind = DriveUploadJob.KIND_DELETE,
            state = state, driveFileId = null,
        )
    }

    private fun change(id: String, trashed: Boolean) =
        """{"fileId":"$id","removed":false,"file":{"id":"$id","trashed":$trashed,"size":"100",""" +
            """"appProperties":{"assetId":"$asset","kind":"media"}}}"""

    /** Every argument is one page of changes. */
    private fun reconcile(vararg pages: List<String>): ReconcileResult = runBlocking {
        marks.clear()
        postJson.clear()
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "t0")
        prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
        pages.forEachIndexed { index, changes ->
            val token = if (index < pages.lastIndex) "nextPageToken" else "newStartPageToken"
            server.enqueue(
                MockResponse.Builder().code(200)
                    .body("""{"changes":[${changes.joinToString(",")}],"$token":"t${index + 1}"}""").build(),
            )
        }
        DriveChangesReconciler(
            api = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload")),
            tokenProvider = object : DriveTokenProvider {
                override suspend fun getAccessToken() = "t"
                override suspend fun refreshAccessToken(failedToken: String) = "t"
            },
            jobStore = store,
            scheduler = sink,
            mediaResolver = {
                val source = object : DriveUploadSource {
                    override val totalSize = 100L
                    override fun openInputStream(offset: Long) = ByteArrayInputStream(ByteArray(100))
                }
                ResolvedDriveSource(source, 100L, "image/jpeg", "a.jpg")
            },
            prefs = prefs,
            autoBackup = { true },
            nowMs = { 1_000_000L },
            postJsonEnqueue = { posts, reason ->
                postJson.add(reason)
                posts.size
            },
        ).reconcile(force = true)
    }

    private fun assertUntouched(result: ReconcileResult) {
        assertEquals("changes", result.mode)
        assertEquals(0, result.missing)
        assertEquals(emptyList<DriveJobState>(), marks)
        assertEquals(emptyList<String>(), postJson)
        assertEquals("new", jobs.getValue(asset).driveFileId)
    }

    @Test
    fun `the trashed former file does not queue the new one`() {
        assertUntouched(reconcile(listOf(change("old", true), change("new", false))))
        assertUntouched(reconcile(listOf(change("new", false), change("old", true))))
        assertUntouched(reconcile(listOf(change("old", true)), listOf(change("new", false))))
    }

    @Test
    fun `the trashed former file counts for nothing after a delete task`() {
        for (state in listOf(DriveJobState.DONE, DriveJobState.CANCELLED)) {
            deleted(state)
            assertUntouched(reconcile(listOf(change("old", true))))
        }
    }

    @Test
    fun `the new file is still queued when it is trashed itself`() {
        deleted()
        val result = reconcile(listOf(change("old", true), change("new", true)))
        assertEquals(1, result.requeued)
        assertEquals(listOf(DriveJobState.QUEUED), marks)
    }

    @Test
    fun `only the last state of a file counts`() {
        assertUntouched(reconcile(listOf(change("new", true), change("new", false))))
        assertUntouched(reconcile(listOf(change("new", true)), listOf(change("new", false))))
        val result = reconcile(listOf(change("new", false), change("new", true), change("new", true)))
        assertEquals(1, result.missing)
        assertEquals(listOf(DriveJobState.QUEUED), marks)
    }
}
