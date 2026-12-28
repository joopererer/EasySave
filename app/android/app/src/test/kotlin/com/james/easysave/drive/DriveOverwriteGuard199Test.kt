package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.CopyOnWriteArrayList

/** Media already on Drive is never replaced, however an upload gets queued. */
class DriveOverwriteGuard199Test {
    private class Stored(val assetId: String, val kind: String, var bytes: ByteArray, var trashed: Boolean = false)

    /** Keeps files like Drive does, and every request that could change one. */
    private inner class FakeDrive : Dispatcher() {
        val files = ConcurrentHashMap<String, Stored>()
        val updates = CopyOnWriteArrayList<String>()
        private val sessions = ConcurrentHashMap<String, Pair<String, Stored>>()
        private var next = 0

        override fun dispatch(request: RecordedRequest): MockResponse {
            val url = request.url
            val path = url.encodedPath
            val body = { request.body ?: okio.ByteString.EMPTY }
            fun json(value: JSONObject) = MockResponse.Builder().code(200).body(value.toString()).build()
            if (request.method == "DELETE" || (request.method == "PATCH" && !path.startsWith("/upload"))) {
                updates.add("${request.method} $path")
            }
            return when {
                path == "/session" -> {
                    val (id, stored) = sessions.getValue(url.queryParameter("id")!!)
                    stored.bytes = body().toByteArray()
                    files[id] = stored
                    json(describe(id, stored))
                }
                path.startsWith("/upload") -> {
                    val meta = JSONObject(body().utf8())
                    val props = meta.optJSONObject("appProperties") ?: JSONObject()
                    val target = path.substringAfter("/drive/v3/files/", "")
                    val id = if (request.method == "PATCH") {
                        updates.add("PATCH $path")
                        target
                    } else {
                        "new${next++}"
                    }
                    sessions[id] = id to Stored(props.optString("assetId"), props.optString("kind"), ByteArray(0))
                    MockResponse.Builder().code(200)
                        .addHeader("Location", server.url("/session?id=$id").toString()).build()
                }
                url.queryParameter("q")?.contains("assetId") == true -> {
                    val wanted = Regex("value='([^']*)'").find(url.queryParameter("q")!!)!!.groupValues[1]
                    json(
                        JSONObject().put(
                            "files",
                            JSONArray(files.filter { it.value.assetId == wanted && !it.value.trashed }
                                .map { describe(it.key, it.value) }),
                        ),
                    )
                }
                else -> json(JSONObject().put("id", "folder").put("trashed", false).put("files", JSONArray()))
            }
        }

        private fun describe(id: String, stored: Stored) = JSONObject()
            .put("id", id).put("size", "${stored.bytes.size}").put("md5Checksum", md5(stored.bytes))
            .put("trashed", stored.trashed)
    }

    private class Jobs : DriveJobStore {
        val map = ConcurrentHashMap<String, DriveUploadJob>()
        /** Counts how often a job was taken up, to tell a new run from the old result. */
        val runs = AtomicInteger()
        override fun upsertJob(job: DriveUploadJob) {
            map[job.assetId] = job
            if (!job.state.isTerminal) runs.incrementAndGet()
        }
        override fun getJob(assetId: String) = map[assetId]
        override fun getAllJobs() = map.values.toList()
        override fun deleteJob(assetId: String) { map.remove(assetId) }
        override fun clearCompletedJobs() = 0
        override fun clearAllJobs() = map.clear()
    }

    private class Folders : DriveFolderCache {
        private val map = ConcurrentHashMap(
            mapOf(
                "root/EasySave" to "root", "root/media" to "media", "media/xhs" to "xhs",
            ),
        )
        override fun getFolderId(folderKey: String) = map[folderKey]
        override fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String) {
            map[folderKey] = folderId
        }
        override fun deleteFolderId(folderKey: String) { map.remove(folderKey) }
        override fun clearAllFolders() = map.clear()
    }

    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private val asset = "xhs:p1#1:main"
    private val original = ByteArray(900) { 1 }
    private lateinit var server: MockWebServer
    private lateinit var drive: FakeDrive
    private lateinit var jobs: Jobs
    private lateinit var scope: CoroutineScope
    private val local = ConcurrentHashMap<String, ByteArray>()

    @Before
    fun setUp() {
        server = MockWebServer()
        drive = FakeDrive()
        server.dispatcher = drive
        server.start()
        jobs = Jobs()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        drive.files["cloud"] = Stored(asset, "media", original)
    }

    @After
    fun tearDown() {
        scope.cancel()
        server.close()
    }

    private fun md5(bytes: ByteArray) =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun source(bytes: ByteArray) = object : DriveUploadSource {
        override val totalSize = bytes.size.toLong()
        override fun openInputStream(offset: Long) = ByteArrayInputStream(bytes, offset.toInt(), bytes.size)
    }

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    private fun scheduler() = DriveUploadScheduler(
        jobStore = jobs,
        folderCache = Folders(),
        apiClient = api(),
        tokenProvider = tokens,
        mediaResolver = { id -> local[id]?.let { ResolvedDriveSource(source(it), it.size.toLong(), "image/jpeg", "a.jpg") } },
        networkChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
        },
        scope = scope,
        backoffSeconds = listOf(0L),
        initialWifiOnly = false,
        networkEvalDelayMs = 0L,
        networkGraceRetryDelayMs = 0L,
    )

    private fun job(mediaId: String = "1", state: DriveJobState = DriveJobState.QUEUED) = DriveUploadJob(
        assetId = asset, mediaId = mediaId, platform = "xhs", postId = "p1", itemIndex = 1, role = "main",
        fileName = "a.jpg", mimeType = "image/jpeg", downloadedAt = 1L, expectedSize = 1L, state = state,
    )

    /** The end of a run that began after [runs] had this value. */
    private fun endedAfter(runs: Int): DriveUploadJob {
        val end = System.currentTimeMillis() + 10_000
        while (jobs.runs.get() == runs) {
            if (System.currentTimeMillis() > end) throw AssertionError("not taken up again: ${jobs.getJob(asset)?.state}")
            Thread.sleep(10)
        }
        return ended()
    }

    private fun ended(): DriveUploadJob {
        val end = System.currentTimeMillis() + 10_000
        while (System.currentTimeMillis() < end) {
            jobs.getJob(asset)?.takeIf { it.state.isTerminal }?.let { return it }
            Thread.sleep(10)
        }
        throw AssertionError("still ${jobs.getJob(asset)?.state}")
    }

    private fun assertCloudUntouched() {
        assertEquals(emptyList<String>(), drive.updates)
        assertArrayEquals(original, drive.files.getValue("cloud").bytes)
        assertEquals(1, drive.files.size)
    }

    @Test
    fun `lost records - a queued file that differs is skipped with its kind`() = runBlocking {
        for ((bytes, reason) in listOf(
            ByteArray(300) { 2 } to "local_smaller",
            ByteArray(950) { 2 } to "local_larger",
            ByteArray(900) { 2 } to "local_md5",
        )) {
            jobs.clearAllJobs()
            local["1"] = bytes
            scheduler().enqueue(listOf(job()))
            val result = ended()
            assertEquals(DriveJobState.SKIPPED, result.state)
            assertEquals(reason, result.reason)
            assertEquals("cloud", result.driveFileId)
            assertCloudUntouched()
        }
    }

    @Test
    fun `lost records - an identical file is only linked again`() = runBlocking {
        local["1"] = original
        scheduler().enqueue(listOf(job()))
        val result = ended()
        assertEquals(DriveJobState.DONE, result.state)
        assertEquals("cloud", result.driveFileId)
        assertCloudUntouched()
    }

    @Test
    fun `any identical copy counts when Drive has several`() = runBlocking {
        drive.files["copy"] = Stored(asset, "media", ByteArray(300) { 2 })
        local["1"] = ByteArray(300) { 2 }
        scheduler().enqueue(listOf(job()))
        assertEquals("copy", ended().driveFileId)
        assertEquals(emptyList<String>(), drive.updates)
    }

    @Test
    fun `rebuilt history queues the file under a new media id`() = runBlocking {
        jobs.upsertJob(job("1", DriveJobState.SKIPPED).copy(reason = "local_smaller", driveFileId = "cloud"))
        local["77"] = ByteArray(300) { 2 }
        val runs = jobs.runs.get()
        scheduler().enqueue(listOf(job("77")))
        assertEquals("local_smaller", endedAfter(runs).reason)
        assertCloudUntouched()
    }

    @Test
    fun `backing up by hand again follows the same rule`() = runBlocking {
        for (state in listOf(DriveJobState.SKIPPED, DriveJobState.FAILED, DriveJobState.CLOUD_MISSING)) {
            jobs.upsertJob(job(state = state))
            local["1"] = ByteArray(300) { 2 }
            val runs = jobs.runs.get()
            scheduler().retry(asset)
            assertEquals(DriveJobState.SKIPPED, endedAfter(runs).state)
            assertCloudUntouched()
        }
    }

    @Test
    fun `a file missing on Drive is uploaded as a new one`() = runBlocking {
        drive.files.getValue("cloud").trashed = true
        local["1"] = ByteArray(300) { 2 }
        jobs.upsertJob(job(state = DriveJobState.CLOUD_MISSING))
        val runs = jobs.runs.get()
        scheduler().retry(asset)
        val result = endedAfter(runs)
        assertEquals("${result.reason}", DriveJobState.DONE, result.state)
        assertTrue(result.driveFileId != "cloud")
        assertEquals(emptyList<String>(), drive.updates)
        assertArrayEquals(original, drive.files.getValue("cloud").bytes)
        assertArrayEquals(ByteArray(300) { 2 }, drive.files.getValue(result.driveFileId!!).bytes)
    }

    @Test
    fun `an update session of an earlier version is not resumed`() {
        val api = api()
        assertTrue(api.updatesExistingFile("https://www.googleapis.com/upload/drive/v3/files/abc?uploadType=resumable&upload_id=1"))
        assertTrue(!api.updatesExistingFile("https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&upload_id=1"))
        assertTrue(!api.updatesExistingFile(null))
    }

    @Test
    fun `the client itself refuses to replace media`() = runBlocking {
        val props = DriveApiClient.buildMediaAppProperties("xhs", "p1", 1)
        for ((existing, session) in listOf(
            "cloud" to null,
            null to "https://www.googleapis.com/upload/drive/v3/files/cloud?upload_id=1",
        )) {
            try {
                api().uploadSourceResumable(
                    uploadId = asset, source = source(ByteArray(3)), sourceLabel = "x", fileName = "a", mimeType = "image/jpeg",
                    folderId = "xhs", assetId = asset, tokenProvider = tokens, appProperties = props,
                    existingFileId = existing, initialSessionUri = session,
                )
                fail("replaced")
            } catch (e: DriveApiException) {
                assertEquals("overwrite_blocked", e.code)
            }
        }
        assertCloudUntouched()
    }
}
