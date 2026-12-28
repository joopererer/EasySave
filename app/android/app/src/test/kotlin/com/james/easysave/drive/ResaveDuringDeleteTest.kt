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
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** A post that is saved again always ends up with a live copy on Drive (build 209). */
class ResaveDuringDeleteTest {
    private class Stored(val assetId: String, val bytes: ByteArray, @Volatile var trashed: Boolean = false)

    private inner class FakeDrive : Dispatcher() {
        val files = ConcurrentHashMap<String, Stored>()

        /** The search still lists trashed files, like the real index shortly after a delete. */
        @Volatile var staleIndex = false
        @Volatile var trashStatus = 200
        @Volatile var metadataStatus = 200

        /** Trashing this file waits for [release]. */
        @Volatile var holdTrashOf: String? = null
        val trashStarted = CountDownLatch(1)
        val release = CountDownLatch(1)
        private val sessions = ConcurrentHashMap<String, String>()

        /** Every request as `METHOD path`. */
        val requests = CopyOnWriteArrayList<String>()

        /** Answers the parts of a batch in reverse, like Drive may; null: the batch itself fails. */
        @Volatile var batchStatus = 200
        val uploads get() = requests.count { it.startsWith("POST /upload") }

        private fun batch(body: String): MockResponse {
            if (batchStatus != 200) return MockResponse.Builder().code(batchStatus).body("{}").build()
            val parts = Regex("Content-ID: <(copy\\d+)>[\\s\\S]*?GET /drive/v3/files/([^? ]+)").findAll(body)
                .map { it.groupValues[1] to it.groupValues[2] }.toList().reversed()
            val out = parts.joinToString("") { (part, id) ->
                val (line, text) = when {
                    metadataStatus != 200 -> "HTTP/1.1 $metadataStatus Error" to "{\"error\":{}}"
                    files.containsKey(id) -> "HTTP/1.1 200 OK" to describe(id).toString()
                    else -> "HTTP/1.1 404 Not Found" to "{\"error\":{}}"
                }
                "--b1\r\nContent-Type: application/http\r\nContent-ID: <response-$part>\r\n\r\n" +
                    "$line\r\nContent-Type: application/json\r\n\r\n$text\r\n"
            }
            return MockResponse.Builder().code(200).addHeader("Content-Type", "multipart/mixed; boundary=b1")
                .body("$out--b1--\r\n").build()
        }

        override fun dispatch(request: RecordedRequest): MockResponse {
            val url = request.url
            val path = url.encodedPath
            val bytes = { (request.body ?: okio.ByteString.EMPTY).toByteArray() }
            fun json(value: JSONObject) = MockResponse.Builder().code(200).body(value.toString()).build()
            fun error(code: Int) = MockResponse.Builder().code(code).body("{}").build()
            val id = path.substringAfter("/drive/v3/files/", "")
            requests.add("${request.method} $path")
            if (path == "/batch/drive/v3") return batch(String(bytes()))
            return when {
                path == "/session" -> {
                    val session = url.queryParameter("id")!!
                    files[session] = Stored(sessions.getValue(session), bytes())
                    json(describe(session))
                }
                path.startsWith("/upload") -> {
                    val props = JSONObject(String(bytes())).getJSONObject("appProperties")
                    val session = "new${sessions.size}"
                    sessions[session] = props.getString("assetId")
                    MockResponse.Builder().code(200)
                        .addHeader("Location", server.url("/session?id=$session").toString()).build()
                }
                request.method == "PATCH" -> {
                    if (id == holdTrashOf) {
                        trashStarted.countDown()
                        release.await(10, TimeUnit.SECONDS)
                    }
                    if (trashStatus != 200) return error(trashStatus)
                    files.getValue(id).trashed = true
                    json(describe(id))
                }
                url.queryParameter("q")?.contains("assetId") == true -> {
                    val wanted = Regex("value='([^']*)'").find(url.queryParameter("q")!!)!!.groupValues[1]
                    json(
                        JSONObject().put(
                            "files",
                            JSONArray(files.filter { it.value.assetId == wanted && (staleIndex || !it.value.trashed) }
                                .map { describe(it.key) }),
                        ),
                    )
                }
                id.startsWith("lost") -> error(404)
                files.containsKey(id) -> if (metadataStatus == 200) json(describe(id)) else error(metadataStatus)
                else -> json(JSONObject().put("id", "folder").put("trashed", false).put("files", JSONArray()))
            }
        }

        private fun describe(id: String): JSONObject {
            val stored = files.getValue(id)
            return JSONObject().put("id", id).put("size", "${stored.bytes.size}")
                .put("md5Checksum", md5(stored.bytes)).put("trashed", stored.trashed)
        }
    }

    private class Jobs : DriveJobStore {
        val map = ConcurrentHashMap<String, DriveUploadJob>()
        override fun upsertJob(job: DriveUploadJob) { map[job.assetId] = job }
        override fun getJob(assetId: String) = map[assetId]
        override fun getAllJobs() = map.values.toList()
        override fun deleteJob(assetId: String) { map.remove(assetId) }
        override fun clearCompletedJobs() = 0
        override fun clearAllJobs() = map.clear()
    }

    private class Folders : DriveFolderCache {
        private val map = ConcurrentHashMap(
            mapOf("root/EasySave" to "root", "root/media" to "media", "media/xhs" to "xhs"),
        )
        override fun getFolderId(folderKey: String) = map[folderKey]
        override fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String) {
            map[folderKey] = folderId
        }
        override fun deleteFolderId(folderKey: String) { map.remove(folderKey) }
        override fun clearAllFolders() = map.clear()
    }

    private val asset = "xhs:p1#1:main"
    private val other = "xhs:p2#1:main"
    private val content = ByteArray(900) { 1 }
    private lateinit var server: MockWebServer
    private lateinit var drive: FakeDrive
    private lateinit var jobs: Jobs
    private lateinit var scope: CoroutineScope
    private val local = ConcurrentHashMap<String, ByteArray>()
    private val events = CopyOnWriteArrayList<DriveUploadProgressEvent>()
    @Volatile private var online = true
    @Volatile private var signedIn = true
    private var retryMs = 600_000L

    @Before
    fun setUp() {
        server = MockWebServer()
        drive = FakeDrive()
        server.dispatcher = drive
        server.start()
        jobs = Jobs()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        drive.files["old"] = Stored(asset, content)
        drive.files["other"] = Stored(other, content)
        jobs.upsertJob(media(asset, DriveJobState.DONE, "old"))
        jobs.upsertJob(media(other, DriveJobState.DONE, "other"))
        local["1"] = content
        online = true
        signedIn = true
    }

    @After
    fun tearDown() {
        drive.release.countDown()
        scope.cancel()
        server.close()
    }

    private fun md5(bytes: ByteArray) =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun source(bytes: ByteArray) = object : DriveUploadSource {
        override val totalSize = bytes.size.toLong()
        override fun openInputStream(offset: Long) = ByteArrayInputStream(bytes, offset.toInt(), bytes.size)
    }

    private suspend fun scheduler(): DriveUploadScheduler {
        val sched = DriveUploadScheduler(
            jobStore = jobs,
            folderCache = Folders(),
            apiClient = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload")),
            tokenProvider = object : DriveTokenProvider {
                override suspend fun getAccessToken() =
                    if (signedIn) "t" else throw DriveApiException("needs_auth", "signed out", 401)
                override suspend fun refreshAccessToken(failedToken: String) = "t"
            },
            mediaResolver = { id ->
                local[id]?.let { ResolvedDriveSource(source(it), it.size.toLong(), "image/jpeg", "a.jpg") }
            },
            networkChecker = object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = online
            },
            scope = scope,
            eventListener = { events.add(it) },
            backoffSeconds = listOf(0L),
            initialWifiOnly = false,
            networkEvalDelayMs = 0L,
            networkGraceRetryDelayMs = 0L,
            confirmRetryMs = retryMs,
        )
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        return sched
    }

    private fun media(assetId: String, state: DriveJobState = DriveJobState.QUEUED, fileId: String? = null) =
        DriveUploadJob(
            assetId = assetId, mediaId = "1", platform = "xhs", postId = assetId.substring(4, 6), itemIndex = assetId[7].digitToInt(),
            role = "main", fileName = "a.jpg", mimeType = "image/jpeg", downloadedAt = 1L, expectedSize = 900L,
            state = state, driveFileId = fileId,
        )

    private fun delete(target: String, state: DriveJobState = DriveJobState.QUEUED) = DriveUploadJob(
        assetId = "delete:$target", mediaId = target, platform = "xhs", postId = target.substring(4, 6),
        itemIndex = 0, role = "delete", fileName = "", mimeType = "", downloadedAt = 1L, expectedSize = 0L,
        state = state, kind = DriveUploadJob.KIND_DELETE,
    )

    private fun waitFor(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 10_000
        while (!condition()) {
            if (System.currentTimeMillis() > end) throw AssertionError("$what; jobs=${jobs.map}")
            Thread.sleep(5)
        }
    }

    private fun live(assetId: String = asset) = drive.files.filter { it.value.assetId == assetId && !it.value.trashed }

    /** The record is done, and the file it names is on Drive with the content of the phone. */
    private fun assertBackedUp() {
        waitFor("no live backup") {
            val job = jobs.getJob(asset)
            job?.state == DriveJobState.DONE && live().containsKey(job.driveFileId)
        }
        assertArrayEquals(content, live().getValue(jobs.getJob(asset)!!.driveFileId!!).bytes)
        assertEquals(1, live().size)
    }

    private suspend fun holdDeleteOf(target: String, fileId: String): DriveUploadScheduler {
        drive.holdTrashOf = fileId
        val sched = scheduler()
        sched.enqueue(listOf(delete(target)))
        assertTrue(drive.trashStarted.await(10, TimeUnit.SECONDS))
        return sched
    }

    @Test
    fun `saved again while its delete waits - the delete never runs and the copy stays`() = runBlocking {
        val sched = holdDeleteOf(other, "other")
        sched.enqueue(listOf(delete(asset)))
        sched.enqueue(listOf(media(asset)))
        sched.awaitActorIdle()
        assertEquals(DriveJobState.CANCELLED, jobs.getJob("delete:$asset")!!.state)
        drive.release.countDown()
        waitFor("queue not finished") { sched.isIdle() && jobs.getJob("delete:$other")?.state == DriveJobState.DONE }
        assertBackedUp()
        assertEquals("old", jobs.getJob(asset)!!.driveFileId)
        assertTrue(live(other).isEmpty())
    }

    @Test
    fun `saved again while its delete runs - the new file is uploaded after it`() = runBlocking {
        for (stale in listOf(false, true)) {
            drive.staleIndex = stale
            val sched = holdDeleteOf(asset, "old")
            sched.enqueue(listOf(media(asset)))
            sched.awaitActorIdle()
            assertEquals(DriveJobState.QUEUED, jobs.getJob(asset)!!.state)
            drive.release.countDown()
            assertBackedUp()
            assertTrue(drive.files.getValue("old").trashed)
            tearDown()
            setUp()
        }
    }

    @Test
    fun `saved again after its delete - a file the index still lists does not count`() = runBlocking {
        drive.staleIndex = true
        val sched = scheduler()
        sched.enqueue(listOf(delete(asset)))
        waitFor("delete not done") { jobs.getJob("delete:$asset")?.state == DriveJobState.DONE }
        sched.awaitActorIdle()
        assertNull(jobs.getJob(asset))
        sched.enqueue(listOf(media(asset)))
        assertBackedUp()
        assertTrue(jobs.getJob(asset)!!.driveFileId != "old")
    }

    @Test
    fun `a delete that fails after the file was saved again cannot be retried`() = runBlocking {
        val sched = holdDeleteOf(asset, "old")
        sched.enqueue(listOf(media(asset)))
        sched.awaitActorIdle()
        drive.trashStatus = 403
        drive.release.countDown()
        assertBackedUp()
        assertEquals(DriveJobState.CANCELLED, jobs.getJob("delete:$asset")!!.state)
        drive.trashStatus = 200
        sched.send(DriveSchedulerEvent.RetryAllFailed)
        sched.awaitActorIdle()
        assertBackedUp()
    }

    @Test
    fun `an earlier failed delete is dropped too`() = runBlocking {
        jobs.upsertJob(delete(asset, DriveJobState.FAILED))
        val sched = scheduler()
        sched.enqueue(listOf(media(asset)))
        sched.awaitActorIdle()
        assertEquals(DriveJobState.CANCELLED, jobs.getJob("delete:$asset")!!.state)
        assertBackedUp()
    }

    @Test
    fun `a restart during the delete does not run it after the upload`() = runBlocking {
        jobs.upsertJob(delete(asset, DriveJobState.UPLOADING))
        jobs.upsertJob(media(asset))
        val sched = scheduler()
        waitFor("queue not finished") { sched.isIdle() && jobs.getJob(asset)?.state == DriveJobState.DONE }
        assertEquals(DriveJobState.CANCELLED, jobs.getJob("delete:$asset")!!.state)
        assertBackedUp()
    }

    @Test
    fun `an old finished record without a live copy is uploaded again`() = runBlocking {
        jobs.upsertJob(delete(asset, DriveJobState.CANCELLED))
        drive.files.getValue("old").trashed = true
        scheduler().enqueue(listOf(media(asset)))
        assertBackedUp()
    }

    @Test
    fun `a post without a delete task is saved again without asking Drive`() = runBlocking {
        jobs.upsertJob(delete(other, DriveJobState.CANCELLED))
        val sched = scheduler()
        sched.enqueue(listOf(media(asset).copy(mediaId = "2")))
        sched.awaitActorIdle()
        assertEquals(DriveJobState.DONE, jobs.getJob(asset)!!.state)
        assertEquals("2", jobs.getJob(asset)!!.mediaId)
        // Nothing reports a question or an upload that does not happen.
        Thread.sleep(200)
        assertEquals(emptyList<String>(), drive.requests.toList())
    }

    @Test
    fun `without an answer the file waits and nothing is uploaded`() = runBlocking {
        val problems = listOf<Pair<() -> Unit, () -> Unit>>(
            { online = false } to { online = true },
            { signedIn = false } to { signedIn = true },
            { drive.metadataStatus = 500 } to { drive.metadataStatus = 200 },
        )
        for ((begin, end) in problems) {
            jobs.upsertJob(delete(asset, DriveJobState.CANCELLED))
            begin()
            val sched = scheduler()
            sched.enqueue(listOf(media(asset)))
            sched.awaitActorIdle()
            // Nothing reports a question or an upload that does not happen.
            Thread.sleep(200)
            sched.awaitActorIdle()
            assertTrue(jobs.getJob(asset)!!.awaitsCopy)
            assertTrue(jobs.getJob(asset)!!.unchecked)
            assertEquals("old", jobs.getJob(asset)!!.driveFileId)
            sched.send(DriveSchedulerEvent.RetryAllFailed)
            sched.awaitActorIdle()
            assertTrue(jobs.getJob(asset)!!.awaitsCopy)

            // The question survives a restart and is asked again once it can be answered.
            scope.cancel()
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
            val restarted = scheduler()
            assertTrue(jobs.getJob(asset)!!.awaitsCopy)
            // Nothing reports a question or an upload that does not happen.
            Thread.sleep(200)
            end()
            restarted.send(DriveSchedulerEvent.NetworkChanged(true))
            assertBackedUp()
            assertEquals("old", jobs.getJob(asset)!!.driveFileId)
            assertEquals(0, drive.uploads)
            tearDown()
            setUp()
        }
    }

    @Test
    fun `a file that waits is asked for again without a network change`() = runBlocking {
        jobs.upsertJob(delete(asset, DriveJobState.CANCELLED))
        retryMs = 50L
        drive.metadataStatus = 500
        scheduler().enqueue(listOf(media(asset)))
        waitFor("asked once only") { drive.requests.size >= 3 }
        assertTrue(jobs.getJob(asset)!!.awaitsCopy)
        drive.metadataStatus = 200
        assertBackedUp()
        assertEquals(0, drive.uploads)
    }

    private fun postOfThree(): List<DriveUploadJob> {
        drive.files.clear()
        jobs.map.clear()
        jobs.upsertJob(delete("xhs:p1#1:main", DriveJobState.CANCELLED))
        return (1..3).map { index ->
            val id = "xhs:p1#$index:main"
            // The third file is not on Drive any more.
            if (index < 3) drive.files["f$index"] = Stored(id, content)
            jobs.upsertJob(media(id, DriveJobState.DONE, if (index < 3) "f$index" else "lost"))
            media(id)
        }
    }

    @Test
    fun `the files of a post are asked for in one request and only the missing ones are uploaded`() = runBlocking {
        val saved = postOfThree()
        drive.files.getValue("f2").trashed = true
        scheduler().enqueue(saved)
        waitFor("not finished") {
            jobs.map.values.filter { it.kind == DriveUploadJob.KIND_MEDIA }
                .all { it.state == DriveJobState.DONE && live(it.assetId).containsKey(it.driveFileId) }
        }
        assertEquals("f1", jobs.getJob("xhs:p1#1:main")!!.driveFileId)
        assertEquals(1, drive.requests.count { it == "POST /batch/drive/v3" })
        assertEquals(0, drive.requests.count { it.startsWith("GET /drive/v3/files/f") || it.endsWith("/lost") })
        assertEquals(2, drive.uploads)
    }

    @Test
    fun `a refused batch falls back to single requests, a failing one waits`() = runBlocking {
        drive.batchStatus = 503
        val saved = postOfThree()
        val sched = scheduler()
        sched.enqueue(saved)
        waitFor("not asked") { drive.requests.size == 1 }
        // Nothing reports a question or an upload that does not happen.
        Thread.sleep(200)
        sched.awaitActorIdle()
        assertTrue(saved.all { jobs.getJob(it.assetId)!!.awaitsCopy })
        drive.batchStatus = 404
        sched.send(DriveSchedulerEvent.ConfirmCopies)
        waitFor("not finished") {
            saved.all { jobs.getJob(it.assetId)!!.let { job ->
                job.state == DriveJobState.DONE && live(job.assetId).containsKey(job.driveFileId) } }
        }
        assertEquals(1, drive.uploads)
    }

    @Test
    fun `a record that was not compared yet stays so once its copy is confirmed`() = runBlocking {
        jobs.upsertJob(delete(asset, DriveJobState.CANCELLED))
        jobs.upsertJob(media(asset, DriveJobState.SKIPPED, "old").copy(reason = DriveUploadJob.PENDING_CHECK))
        scheduler().enqueue(listOf(media(asset)))
        waitFor("not asked") { drive.requests.isNotEmpty() }
        waitFor("not settled") { jobs.getJob(asset)!!.reason == DriveUploadJob.PENDING_CHECK }
        assertEquals(DriveJobState.SKIPPED, jobs.getJob(asset)!!.state)
    }

    @Test
    fun `deleting again while the first delete runs keeps the saved file out of Drive`() = runBlocking {
        val sched = holdDeleteOf(asset, "old")
        sched.enqueue(listOf(media(asset)))
        sched.enqueue(listOf(delete(asset)))
        sched.awaitActorIdle()
        drive.release.countDown()
        waitFor("queue not finished") { sched.isIdle() }
        sched.awaitActorIdle()
        assertNull(jobs.getJob(asset))
        assertTrue(live().isEmpty())
    }

    @Test
    fun `saving a post drops only its own waiting deletes`() = runBlocking {
        val third = "xhs:p3#1:main"
        val sched = holdDeleteOf(other, "other")
        sched.enqueue(listOf(delete(asset), delete(third)))
        sched.cancelDeletes("xhs", "p1")
        sched.cancelDeletes("xhs", "p2")
        sched.awaitActorIdle()
        assertEquals(DriveJobState.CANCELLED, jobs.getJob("delete:$asset")!!.state)
        assertEquals(DriveJobState.QUEUED, jobs.getJob("delete:$third")!!.state)
        assertEquals(DriveJobState.UPLOADING, jobs.getJob("delete:$other")!!.state)
    }

    @Test
    fun `the same file queued twice is uploaded once`() = runBlocking {
        val sched = holdDeleteOf(asset, "old")
        // The files that were known and the new ones arrive as two lists, and an
        // acknowledged save may be reported again while the upload waits or is done.
        sched.enqueue(listOf(media(asset)), known = true)
        sched.enqueue(listOf(media(asset), media(asset)))
        sched.awaitActorIdle()
        drive.release.countDown()
        assertBackedUp()
        val uploaded = jobs.getJob(asset)!!.driveFileId
        sched.enqueue(listOf(media(asset)))
        sched.awaitActorIdle()
        assertBackedUp()
        assertEquals(uploaded, jobs.getJob(asset)!!.driveFileId)
        assertEquals(1, drive.uploads)
        assertEquals(1, events.count { it.assetId == asset && it.state == DriveJobState.QUEUED })
    }

    @Test
    fun `events say what kind of task they are about`() = runBlocking {
        val sched = scheduler()
        sched.enqueue(listOf(delete(asset)))
        waitFor("delete not done") { events.any { it.assetId == "delete:$asset" && it.state == DriveJobState.DONE } }
        sched.enqueue(listOf(media(asset)))
        assertBackedUp()
        assertEquals(setOf("delete"), events.filter { it.assetId == "delete:$asset" }.map { it.kind }.toSet())
        assertEquals(setOf("media"), events.filter { it.assetId == asset }.map { it.kind }.toSet())
    }
}
