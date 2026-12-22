package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.SocketEffect
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class DriveUploadSchedulerTest {

    private val waiters = CopyOnWriteArrayList<Pair<() -> Boolean, CompletableDeferred<Unit>>>()

    private fun notifyWaiters() {
        for (entry in waiters) {
            if (entry.first()) {
                if (entry.second.complete(Unit)) {
                    waiters.remove(entry)
                }
            }
        }
    }

    private inner class InMemoryJobStore : DriveJobStore {
        val map = LinkedHashMap<String, DriveUploadJob>()
        @Synchronized
        override fun upsertJob(job: DriveUploadJob) {
            map[job.assetId] = job
            notifyWaiters()
        }

        @Synchronized
        override fun getJob(assetId: String): DriveUploadJob? = map[assetId]

        @Synchronized
        override fun getAllJobs(): List<DriveUploadJob> = map.values.toList()

        @Synchronized
        override fun deleteJob(assetId: String) {
            map.remove(assetId)
            notifyWaiters()
        }

        @Synchronized
        override fun clearCompletedJobs(): Int {
            var count = 0
            for ((id, job) in map.toList()) {
                if (job.state == DriveJobState.DONE || job.state == DriveJobState.SKIPPED) {
                    map[id] = job.copy(queueHidden = true)
                    count++
                }
            }
            notifyWaiters()
            return count
        }

        @Synchronized
        override fun clearAllJobs() {
            map.clear()
            notifyWaiters()
        }
    }

    private class InMemoryFolderCache : DriveFolderCache {
        private val map = LinkedHashMap<String, String>()
        override fun getFolderId(folderKey: String): String? = map[folderKey]
        override fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String) {
            map[folderKey] = folderId
        }

        override fun deleteFolderId(folderKey: String) {
            map.remove(folderKey)
        }

        override fun clearAllFolders() {
            map.clear()
        }
    }

    private class ByteArraySource(private val bytes: ByteArray) : DriveUploadSource {
        override val totalSize: Long get() = bytes.size.toLong()
        override fun openInputStream(offset: Long): InputStream =
            ByteArrayInputStream(bytes, offset.toInt(), bytes.size - offset.toInt())
    }

    private lateinit var server: MockWebServer
    private lateinit var jobStore: InMemoryJobStore
    private lateinit var folderCache: InMemoryFolderCache
    private lateinit var scope: CoroutineScope

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        jobStore = InMemoryJobStore()
        folderCache = InMemoryFolderCache()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    }

    @Test
    fun `buildMediaAssetId matches the Dart canonical badge key`() {        // Must equal DriveBackupCoordinator.badgeKey(...) on the Dart side
        // and the examples in spec/transfer_channel_contract.json.
        assertEquals("xhs:p1#1:main", DriveApiClient.buildMediaAssetId("xhs", "p1", 1, "main"))
        assertEquals("instagram:ig1#3:main", DriveApiClient.buildMediaAssetId("instagram", "ig1", 3, "main"))
        assertEquals("xhs:p1#1:live_video", DriveApiClient.buildMediaAssetId("xhs", "p1", 1, "live_video"))
        assertEquals("xhs:p1#1:xmp", DriveApiClient.buildMediaAssetId("xhs", "p1", 1, "xmp"))
    }

    @Test
    fun `clearCompleted hides done jobs but keeps them for badges`() = runBlocking {
        val sched = makeScheduler(emptyMap())
        sched.pauseQueue("user")
        val done = DriveUploadJob(
            assetId = "xhs:pdone#1:main",
            mediaId = "900",
            platform = "xhs",
            postId = "pdone",
            itemIndex = 1,
            role = "main",
            fileName = "d.jpg",
            mimeType = "image/jpeg",
            downloadedAt = 1700000000000L,
            expectedSize = 100L,
            state = DriveJobState.DONE,
            driveFileId = "drv_keep",
        )
        jobStore.upsertJob(done)
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        assertEquals(1, sched.snapshot().size)

        val hidden = sched.hideCompletedNow()
        assertEquals(1, hidden)
        // Still present in snapshot (badges keep working) but flagged hidden (queue page filters it).
        val after = sched.snapshot().single()
        assertTrue(after.queueHidden)
        assertEquals(DriveJobState.DONE, after.state)
        assertEquals("drv_keep", after.driveFileId) // driveFileId NOT cleared
        // Persisted with queue_hidden=1 through the store upsert.
        assertEquals(true, jobStore.getJob("xhs:pdone#1:main")?.queueHidden)
    }

    @After
    fun tearDown() {
        scope.cancel()
        try {
            server.close()
        } catch (_: Throwable) {
        }
    }

    private fun md5Hex(bytes: ByteArray): String {
        val md = java.security.MessageDigest.getInstance("MD5")
        return md.digest(bytes).joinToString("") { "%02x".format(it) }
    }

    private suspend fun waitUntil(timeoutMs: Long = 5000L, predicate: () -> Boolean) {
        if (predicate()) return
        val deferred = CompletableDeferred<Unit>()
        val entry = predicate to deferred
        waiters.add(entry)
        if (predicate()) {
            if (deferred.complete(Unit)) {
                waiters.remove(entry)
            }
            return
        }
        try {
            withTimeout(timeoutMs) {
                deferred.await()
            }
        } catch (e: TimeoutCancellationException) {
            waiters.remove(entry)
            throw AssertionError("Timed out waiting for condition", e)
        }
    }

    private fun makeScheduler(
        mediaMap: Map<String, ResolvedDriveSource>,
        networkChecker: NetworkCapabilityChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
        },
        tokenProvider: DriveTokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        },
        eventsOut: MutableList<DriveUploadProgressEvent>? = null,
        postJsonBuilder: ((String, String) -> String?)? = null,
    ): DriveUploadScheduler {
        val apiClient = DriveApiClient(
            apiBaseUrl = server.url("/"),
            uploadBaseUrl = server.url("/upload"),
            chunkSizeBytes = 1024L,
        )
        return DriveUploadScheduler(
            jobStore = jobStore,
            folderCache = folderCache,
            apiClient = apiClient,
            tokenProvider = tokenProvider,
            mediaResolver = { mediaId -> mediaMap[mediaId] },
            networkChecker = networkChecker,
            scope = scope,
            eventListener = { ev ->
                eventsOut?.add(ev)
                notifyWaiters()
            },
            onIdleChanged = { notifyWaiters() },
            backoffSeconds = listOf(0L, 0L),
            networkEvalDelayMs = 0L,
            networkGraceWindowMs = 15_000L,
            networkGraceRetryDelayMs = 0L,
            postJsonBuilder = postJsonBuilder,
        )
    }

    @Test
    fun `rejects enqueue when platform is missing or invalid`() = runBlocking {
        val sched = makeScheduler(emptyMap())
        val accepted = sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "other:p1#1:main",
                    mediaId = "1",
                    platform = "other",
                    postId = "p1",
                    itemIndex = 1,
                    role = "main",
                    fileName = "a.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 100L,
                ),
            ),
        )
        assertEquals(0, accepted)
        assertTrue(sched.snapshot().isEmpty())
    }

    @Test
    fun `source_missing skips job without failing`() = runBlocking {
        val events = CopyOnWriteArrayList<DriveUploadProgressEvent>()
        val sched = makeScheduler(emptyMap(), eventsOut = events)
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:p1#1:main",
                    mediaId = "999",
                    platform = "xhs",
                    postId = "p1",
                    itemIndex = 1,
                    role = "main",
                    fileName = "missing.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 100L,
                ),
            ),
        )
        waitUntil { jobStore.getJob("xhs:p1#1:main")?.state == DriveJobState.SKIPPED }
        assertEquals("source_missing", jobStore.getJob("xhs:p1#1:main")?.reason)
    }

    @Test
    fun `existing assetId with same size marks done existing without upload`() = runBlocking {
        val bytes = ByteArray(256) { 1 }
        val sched = makeScheduler(
            mapOf("10" to ResolvedDriveSource(ByteArraySource(bytes), 256L, "image/jpeg", "a.jpg")),
        )
        // findByAssetId returns matching size
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"files":[{"id":"drv_existing","size":"256","md5Checksum":"abc"}]}""")
                .build(),
        )

        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:p2#1:main",
                    mediaId = "10",
                    platform = "xhs",
                    postId = "p2",
                    itemIndex = 1,
                    role = "main",
                    fileName = "a.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 256L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("xhs:p2#1:main")?.state == DriveJobState.DONE }
        val saved = jobStore.getJob("xhs:p2#1:main")!!
        assertEquals("existing", saved.reason)
        assertEquals("drv_existing", saved.driveFileId)
        assertEquals(1, server.requestCount)
    }

    @Test
    fun `existing assetId with different size updates via PATCH files update`() = runBlocking {
        val bytes = ByteArray(512) { 2 }
        val md5 = md5Hex(bytes)
        val sessionUrl = server.url("/upload/session/update").toString()
        val sched = makeScheduler(
            mapOf("11" to ResolvedDriveSource(ByteArraySource(bytes), 512L, "image/jpeg", "b.jpg")),
        )

        // 1. findByAssetId returns different size (256 != 512)
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"files":[{"id":"drv_old_ver","size":"256","md5Checksum":"old"}]}""")
                .build(),
        )
        // 2. PATCH resumable session init
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        // 3. PUT chunk completes
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_old_ver","md5Checksum":"$md5","size":"512"}""")
                .build(),
        )

        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "instagram:ig1#1:main",
                    mediaId = "11",
                    platform = "instagram",
                    postId = "ig1",
                    itemIndex = 1,
                    role = "main",
                    fileName = "b.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 512L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("instagram:ig1#1:main")?.state == DriveJobState.DONE }
        server.takeRequest() // findByAssetId
        val initReq = server.takeRequest()
        assertEquals("PATCH", initReq.method)
        assertTrue(initReq.url.encodedPath.contains("drv_old_ver"))
    }

    @Test
    fun `md5 mismatch deletes uploaded file and marks job failed`() = runBlocking {
        val bytes = ByteArray(300) { 3 }
        val sessionUrl = server.url("/upload/session/badmd5").toString()
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
        folderCache.putFolderId("f_media/x", "f_x", "f_media", "x")

        val sched = makeScheduler(
            mapOf("12" to ResolvedDriveSource(ByteArraySource(bytes), 300L, "video/mp4", "v.mp4")),
        )

        // 1. findByAssetId -> empty
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        // 2-4. verifyCached 3 levels
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"id":"ok","trashed":false}""").build())
        }
        // 6. session init
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        // 7. chunk put returns wrong md5Checksum
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_corrupt","md5Checksum":"00000000000000000000000000000000","size":"300"}""")
                .build(),
        )
        // 8. deleteFile called for drv_corrupt
        server.enqueue(MockResponse.Builder().code(204).build())

        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "x:xpost#1:main",
                    mediaId = "12",
                    platform = "x",
                    postId = "xpost",
                    itemIndex = 1,
                    role = "main",
                    fileName = "v.mp4",
                    mimeType = "video/mp4",
                    downloadedAt = 1700000000000L, // 2023-11
                    expectedSize = 300L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("x:xpost#1:main")?.state == DriveJobState.FAILED }
        assertEquals("md5_mismatch", jobStore.getJob("x:xpost#1:main")?.reason)

        // Confirm DELETE was issued
        var sawDelete = false
        repeat(server.requestCount) {
            val req = server.takeRequest()
            if (req.method == "DELETE" && req.url.encodedPath.endsWith("drv_corrupt")) {
                sawDelete = true
            }
        }
        assertTrue(sawDelete)
    }

    @Test
    fun `live photo two files and xmp sidecar execute sequentially with concurrency 1 and distinct assetIds`() =
        runBlocking {
            val b1 = ByteArray(100) { 1 }
            val b2 = ByteArray(150) { 2 }
            val b3 = ByteArray(80) { 3 }
            folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
            folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
            folderCache.putFolderId("f_media/xhs", "f_xhs", "f_media", "xhs")

            val events = CopyOnWriteArrayList<DriveUploadProgressEvent>()
            val sched = makeScheduler(
                mapOf(
                    "m1" to ResolvedDriveSource(ByteArraySource(b1), 100L, "image/jpeg", "p_1.jpg"),
                    "m2" to ResolvedDriveSource(ByteArraySource(b2), 150L, "video/mp4", "p_1.mp4"),
                    "m3" to ResolvedDriveSource(ByteArraySource(b3), 80L, "application/rdf+xml", "p_1.jpg.xmp"),
                ),
                eventsOut = events,
            )

            // Queue responses for 3 sequential uploads (each: findByAssetId, 3 folder checks, init, put)
            listOf(b1 to "d1", b2 to "d2", b3 to "d3").forEachIndexed { idx, (bytes, drvId) ->
                server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
                repeat(3) {
                    server.enqueue(MockResponse.Builder().code(200).body("""{"id":"ok","trashed":false}""").build())
                }
                val sUrl = server.url("/upload/seq/$idx").toString()
                server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sUrl).build())
                server.enqueue(
                    MockResponse.Builder()
                        .code(200)
                        .body("""{"id":"$drvId","md5Checksum":"${md5Hex(bytes)}","size":"${bytes.size}"}""")
                        .build(),
                )
            }

            sched.enqueue(
                listOf(
                    DriveUploadJob(
                        assetId = "xhs:p9#1:main",
                        mediaId = "m1",
                        platform = "xhs",
                        postId = "p9",
                        itemIndex = 1,
                        role = "main",
                        fileName = "p_1.jpg",
                        mimeType = "image/jpeg",
                        downloadedAt = 1700000000000L,
                        expectedSize = 100L,
                    ),
                    DriveUploadJob(
                        assetId = "xhs:p9#1:live_video",
                        mediaId = "m2",
                        platform = "xhs",
                        postId = "p9",
                        itemIndex = 1,
                        role = "live_video",
                        fileName = "p_1.mp4",
                        mimeType = "video/mp4",
                        downloadedAt = 1700000000000L,
                        expectedSize = 150L,
                    ),
                    DriveUploadJob(
                        assetId = "xhs:p9#1:xmp",
                        mediaId = "m3",
                        platform = "xhs",
                        postId = "p9",
                        itemIndex = 1,
                        role = "xmp",
                        fileName = "p_1.jpg.xmp",
                        mimeType = "application/rdf+xml",
                        downloadedAt = 1700000000000L,
                        expectedSize = 80L,
                    ),
                ),
            )

            waitUntil {
                jobStore.getJob("xhs:p9#1:main")?.state == DriveJobState.DONE &&
                    jobStore.getJob("xhs:p9#1:live_video")?.state == DriveJobState.DONE &&
                    jobStore.getJob("xhs:p9#1:xmp")?.state == DriveJobState.DONE
            }
            assertEquals("d1", jobStore.getJob("xhs:p9#1:main")?.driveFileId)
            assertEquals("d2", jobStore.getJob("xhs:p9#1:live_video")?.driveFileId)
            assertEquals("d3", jobStore.getJob("xhs:p9#1:xmp")?.driveFileId)
        }

    @Test
    fun `restoreFromStore resumes interrupted upload from saved sessionUri`() = runBlocking {
        val bytes = ByteArray(2048) { it.toByte() }
        val md5 = md5Hex(bytes)
        val savedSessionUrl = server.url("/upload/restored/1").toString()

        jobStore.upsertJob(
            DriveUploadJob(
                assetId = "tiktok:t1#1:main",
                mediaId = "20",
                platform = "tiktok",
                postId = "t1",
                itemIndex = 1,
                role = "main",
                fileName = "t1.mp4",
                mimeType = "video/mp4",
                downloadedAt = 1700000000000L,
                expectedSize = 2048L,
                uploadedBytes = 1024L,
                state = DriveJobState.UPLOADING,
                folderId = "f_tt",
                sessionUri = savedSessionUrl,
            ),
        )

        // 1. findByAssetId -> empty (not yet finished on Drive)
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        // 2. ensureMediaFolderPath -> verify 3 cached folders (or create if needed)
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
        folderCache.putFolderId("f_media/tiktok", "f_tt", "f_media", "tiktok")
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"id":"ok","trashed":false}""").build())
        }
        // 3. offset probe on savedSessionUrl returns 308 Range: bytes=0-1023
        server.enqueue(MockResponse.Builder().code(308).addHeader("Range", "bytes=0-1023").build())
        // 4. remaining chunk 1024-2047 completes
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_restored","md5Checksum":"$md5","size":"2048"}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("20" to ResolvedDriveSource(ByteArraySource(bytes), 2048L, "video/mp4", "t1.mp4")),
        )
        sched.restoreFromStore()

        waitUntil { jobStore.getJob("tiktok:t1#1:main")?.state == DriveJobState.DONE }
        assertEquals("drv_restored", jobStore.getJob("tiktok:t1#1:main")?.driveFileId)
    }

    @Test
    fun `notification snapshot reports waiting network with zero running when offline`() = runBlocking {
        val validated = AtomicBoolean(false)
        val checker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated(): Boolean = validated.get()
            override fun isDefaultNetworkUnmetered(): Boolean = false
        }
        val sched = makeScheduler(emptyMap(), networkChecker = checker)
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:poff#1:main",
                    mediaId = "80",
                    platform = "xhs",
                    postId = "poff",
                    itemIndex = 1,
                    role = "main",
                    fileName = "off.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 100L,
                ),
            ),
        )
        sched.awaitActorIdle()
        assertEquals(DriveJobState.WAITING_NETWORK, jobStore.getJob("xhs:poff#1:main")?.state)
        val snap = sched.notificationSnapshot
        // Offline: there are active jobs, all parked for network, none moving bytes.
        assertEquals(1, snap.activeCount)
        assertEquals(0, snap.runningCount)
        assertEquals(false, snap.networkValidated)
        assertEquals(true, snap.wifiOnly)
        assertEquals(false, snap.unmetered)
    }

    @Test
    fun `notification snapshot reports no running job for a queued-but-idle round`() = runBlocking {
        // Validated network but queue paused: job stays queued, never runs.
        val sched = makeScheduler(emptyMap())
        sched.pauseQueue("user")
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:pqueued#1:main",
                    mediaId = "81",
                    platform = "xhs",
                    postId = "pqueued",
                    itemIndex = 1,
                    role = "main",
                    fileName = "q.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 100L,
                ),
            ),
        )
        sched.awaitActorIdle()
        val snap = sched.notificationSnapshot
        assertEquals(1, snap.totalCount)
        assertEquals(0, snap.runningCount)
        assertEquals(true, snap.networkValidated)
    }

    @Test
    fun `waiting_network pauses on IOException and resumes when network becomes validated`() = runBlocking {
        val bytes = ByteArray(2048) { 7 }
        val md5 = md5Hex(bytes)
        val sessionUrl = server.url("/upload/net/1").toString()
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
        folderCache.putFolderId("f_media/xhs", "f_xhs", "f_media", "xhs")

        val validated = AtomicBoolean(true)
        val checker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated(): Boolean = validated.get()
        }

        // 1. findByAssetId
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        // 2. 3 folder checks
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"id":"ok","trashed":false}""").build())
        }
        // 3. session init
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        // 4. chunk 0 drops socket
        server.enqueue(MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build())
        // 5. after recovery: offset probe -> 308 (no Range -> 0)
        server.enqueue(MockResponse.Builder().code(308).build())
        // 6. chunk 0 succeeds
        server.enqueue(MockResponse.Builder().code(308).addHeader("Range", "bytes=0-1023").build())
        // 7. chunk 1 succeeds
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_net","md5Checksum":"$md5","size":"2048"}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("30" to ResolvedDriveSource(ByteArraySource(bytes), 2048L, "video/mp4", "n.mp4")),
            networkChecker = checker,
        )
        // Drop network right before chunk 0
        validated.set(false)

        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:net1#1:main",
                    mediaId = "30",
                    platform = "xhs",
                    postId = "net1",
                    itemIndex = 1,
                    role = "main",
                    fileName = "n.mp4",
                    mimeType = "video/mp4",
                    downloadedAt = 1700000000000L,
                    expectedSize = 2048L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("xhs:net1#1:main")?.state == DriveJobState.WAITING_NETWORK }
        validated.set(true)
        sched.send(DriveSchedulerEvent.NetworkChanged(isAvailable = true))

        waitUntil { jobStore.getJob("xhs:net1#1:main")?.state == DriveJobState.DONE }
        assertEquals("drv_net", jobStore.getJob("xhs:net1#1:main")?.driveFileId)
    }

    @Test
    fun `401 calls clearToken before authorize and recovers with single 401`() = runBlocking {
        val bytes = ByteArray(200) { 9 }
        val md5 = md5Hex(bytes)
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
        folderCache.putFolderId("f_media/xhs", "f_xhs", "f_media", "xhs")

        val cleared = AtomicBoolean(false)
        val authCalls = AtomicInteger(0)
        val cache = DriveTokenCache()
        val provider = CachedDriveTokenProvider(
            cache = cache,
            fetcher = {
                authCalls.incrementAndGet()
                // Simulates Play Services returning the SAME stale token until clearToken is called!
                if (cleared.get()) "fresh_tok" else "stale_tok"
            },
            clearToken = { failedTok ->
                assertEquals("stale_tok", failedTok)
                cleared.set(true)
            },
        )

        // 1. findByAssetId returns 401 on stale_tok
        server.enqueue(MockResponse.Builder().code(401).build())
        // 2. retry findByAssetId with fresh_tok -> 200
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        // 3. 3 folder checks
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"id":"ok","trashed":false}""").build())
        }
        val sUrl = server.url("/upload/401/1").toString()
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_401_ok","md5Checksum":"$md5","size":"200"}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("40" to ResolvedDriveSource(ByteArraySource(bytes), 200L, "image/jpeg", "401.jpg")),
            tokenProvider = provider,
        )
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:a401#1:main",
                    mediaId = "40",
                    platform = "xhs",
                    postId = "a401",
                    itemIndex = 1,
                    role = "main",
                    fileName = "401.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 200L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("xhs:a401#1:main")?.state == DriveJobState.DONE }
        assertTrue(cleared.get())
        assertEquals(2, authCalls.get())
    }

    @Test
    fun `wifiOnly enters waiting_wifi on metered network and resumes on unmetered`() = runBlocking {
        val bytes = ByteArray(128) { 4 }
        val md5 = md5Hex(bytes)
        val unmetered = AtomicBoolean(false)
        val checker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
            override fun isDefaultNetworkUnmetered() = unmetered.get()
        }

        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"fld_ok"}]}""").build())
        }
        val sUrl = server.url("/upload/wifi/1").toString()
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_wifi_ok","md5Checksum":"$md5","size":"128"}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("50" to ResolvedDriveSource(ByteArraySource(bytes), 128L, "image/jpeg", "wifi.jpg")),
            networkChecker = checker,
        )
        sched.setWifiOnly(true)
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:pwifi#1:main",
                    mediaId = "50",
                    platform = "xhs",
                    postId = "pwifi",
                    itemIndex = 1,
                    role = "main",
                    fileName = "wifi.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 128L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("xhs:pwifi#1:main")?.state == DriveJobState.WAITING_WIFI }

        unmetered.set(true)
        sched.send(DriveSchedulerEvent.NetworkChanged(isAvailable = true))

        waitUntil { jobStore.getJob("xhs:pwifi#1:main")?.state == DriveJobState.DONE }
        assertEquals("drv_wifi_ok", jobStore.getJob("xhs:pwifi#1:main")?.driveFileId)
    }

    @Test
    fun `wifiOnly parks an active upload when the network becomes metered`() = runBlocking {
        val unmetered = AtomicBoolean(true)
        val checker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
            override fun isDefaultNetworkUnmetered() = unmetered.get()
        }
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""")
            .headersDelay(5, java.util.concurrent.TimeUnit.SECONDS).build())
        val bytes = ByteArray(128)
        val sched = makeScheduler(
            mapOf("50" to ResolvedDriveSource(ByteArraySource(bytes), 128L, "image/jpeg", "wifi.jpg")),
            networkChecker = checker,
        )
        val assetId = "xhs:wifi-switch#1:main"
        sched.setWifiOnly(true)
        sched.enqueue(listOf(DriveUploadJob(
            assetId, "50", "xhs", "wifi-switch", 1, "main",
            "wifi.jpg", "image/jpeg", 1700000000000L, 128L,
        )))
        waitUntil { jobStore.getJob(assetId)?.state == DriveJobState.UPLOADING }
        unmetered.set(false)
        sched.send(DriveSchedulerEvent.NetworkChanged(isAvailable = true))
        waitUntil { jobStore.getJob(assetId)?.state == DriveJobState.WAITING_WIFI }
        assertNull(jobStore.getJob(assetId)?.driveFileId)
    }

    @Test
    fun `storageQuotaExceeded pauses queue without retry loop`() = runBlocking {
        val bytes = ByteArray(128) { 5 }
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"fld_ok"}]}""").build())
        }
        server.enqueue(
            MockResponse.Builder()
                .code(403)
                .body("""{"error":{"code":403,"errors":[{"reason":"storageQuotaExceeded"}]}}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("51" to ResolvedDriveSource(ByteArraySource(bytes), 128L, "image/jpeg", "q.jpg")),
        )
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:pquota#1:main",
                    mediaId = "51",
                    platform = "xhs",
                    postId = "pquota",
                    itemIndex = 1,
                    role = "main",
                    fileName = "q.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 128L,
                ),
            ),
        )

        waitUntil { sched.queuePausedReason == "storage_quota_exceeded" }
        sched.awaitActorIdle()
        assertEquals(DriveJobState.QUEUED, jobStore.getJob("xhs:pquota#1:main")?.state)
        assertEquals("storage_quota_exceeded", sched.queuePausedReason)
        assertEquals(5, server.requestCount)
    }

    @Test
    fun `needs_reauth pauses queue and resumeQueue completes job`() = runBlocking {
        val bytes = ByteArray(128) { 6 }
        val md5 = md5Hex(bytes)
        var failAuth = true
        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken(): String {
                if (failAuth) throw DriveApiException("needs_reauth", "Needs user consent")
                return "tok_ok"
            }

            override suspend fun refreshAccessToken(failedToken: String) = getAccessToken()
        }

        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"fld_ok"}]}""").build())
        }
        val sUrl = server.url("/upload/reauth/1").toString()
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_reauth_ok","md5Checksum":"$md5","size":"128"}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("52" to ResolvedDriveSource(ByteArraySource(bytes), 128L, "image/jpeg", "r.jpg")),
            tokenProvider = tokenProvider,
        )
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:preauth#1:main",
                    mediaId = "52",
                    platform = "xhs",
                    postId = "preauth",
                    itemIndex = 1,
                    role = "main",
                    fileName = "r.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 128L,
                ),
            ),
        )

        waitUntil { sched.queuePausedReason == "needs_reauth" }
        sched.awaitActorIdle()
        assertEquals(DriveJobState.QUEUED, jobStore.getJob("xhs:preauth#1:main")?.state)

        failAuth = false
        sched.resumeQueue()

        waitUntil { jobStore.getJob("xhs:preauth#1:main")?.state == DriveJobState.DONE }
        sched.awaitActorIdle()
        assertEquals(null, sched.queuePausedReason)
    }

    @Test
    fun `prep step network error enters waiting_network when unvalidated and resumes on restore`() = runBlocking {
        val bytes = ByteArray(128) { 7 }
        val md5 = md5Hex(bytes)
        val validated = AtomicBoolean(true)
        val checker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = validated.get()
            override fun isDefaultNetworkUnmetered() = true
        }

        // 1. findByAssetId fails with network disconnect -> worker checks validated (false) -> waiting_network
        server.enqueue(MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build())
        // 2. After restore: findByAssetId succeeds -> 3 folder checks -> session init -> PUT
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"fld_ok"}]}""").build())
        }
        val sUrl = server.url("/upload/prep/1").toString()
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_prep_ok","md5Checksum":"$md5","size":"128"}""")
                .build(),
        )

        val sched = makeScheduler(
            mapOf("60" to ResolvedDriveSource(ByteArraySource(bytes), 128L, "image/jpeg", "prep.jpg")),
            networkChecker = checker,
        )
        // Flip validated=false right before enqueue? No, we want dispatchNextIfIdle to start worker,
        // and then fail on findByAssetId while network is down:
        // Use a custom checker that becomes false on 2nd call!
        val calls = AtomicInteger(0)
        val flipChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated(): Boolean {
                val c = calls.incrementAndGet()
                return if (c <= 2) true else validated.get()
            }
            override fun isDefaultNetworkUnmetered() = true
        }
        validated.set(false)
        val sched2 = makeScheduler(
            mapOf("60" to ResolvedDriveSource(ByteArraySource(bytes), 128L, "image/jpeg", "prep.jpg")),
            networkChecker = flipChecker,
        )
        sched2.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:pprep#1:main",
                    mediaId = "60",
                    platform = "xhs",
                    postId = "pprep",
                    itemIndex = 1,
                    role = "main",
                    fileName = "prep.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 128L,
                ),
            ),
        )

        waitUntil { jobStore.getJob("xhs:pprep#1:main")?.state == DriveJobState.WAITING_NETWORK }

        validated.set(true)
        sched2.send(DriveSchedulerEvent.NetworkChanged(isAvailable = true))

        waitUntil { jobStore.getJob("xhs:pprep#1:main")?.state == DriveJobState.DONE }
        assertEquals("drv_prep_ok", jobStore.getJob("xhs:pprep#1:main")?.driveFileId)
    }

    @Test
    fun `cancel transitions to CANCELLED and excludes from notificationSummary`() = runBlocking {
        val sched = makeScheduler(emptyMap())
        sched.pauseQueue("user")
        sched.enqueue(
            listOf(
                DriveUploadJob(
                    assetId = "xhs:pc1#1:main",
                    mediaId = "70",
                    platform = "xhs",
                    postId = "pc1",
                    itemIndex = 1,
                    role = "main",
                    fileName = "c1.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000000000L,
                    expectedSize = 100L,
                ),
                DriveUploadJob(
                    assetId = "xhs:pc2#1:main",
                    mediaId = "71",
                    platform = "xhs",
                    postId = "pc2",
                    itemIndex = 1,
                    role = "main",
                    fileName = "c2.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1700000001000L,
                    expectedSize = 100L,
                ),
            ),
        )
        sched.awaitActorIdle()
        assertEquals(2, sched.snapshot().size)
        assertEquals(2, sched.notificationSummary().totalCount)

        sched.cancel("xhs:pc1#1:main")
        sched.awaitActorIdle()
        assertEquals(DriveJobState.CANCELLED, jobStore.getJob("xhs:pc1#1:main")?.state)
        assertEquals(1, sched.notificationSummary().totalCount)

        // Illegal state transitions rejected by transition table
        assertEquals(false, DriveJobState.isValidTransition(DriveJobState.FAILED, DriveJobState.VERIFYING))
        assertEquals(false, DriveJobState.isValidTransition(DriveJobState.CANCELLED, DriveJobState.DONE))
        assertEquals(true, DriveJobState.isValidTransition(DriveJobState.CANCELLED, DriveJobState.QUEUED))
        assertEquals(true, DriveJobState.isValidTransition(DriveJobState.FAILED, DriveJobState.CANCELLED))
    }

    @Test
    fun `removeAllFailed transitions FAILED jobs to CANCELLED and concurrent snapshot reads never throw`() = runBlocking {
        val sched = makeScheduler(emptyMap())
        sched.pauseQueue("user")

        val jobs = (1..20).map { idx ->
            DriveUploadJob(
                assetId = "xhs:pconc#$idx:main",
                mediaId = "${100 + idx}",
                platform = "xhs",
                postId = "pconc",
                itemIndex = idx,
                role = "main",
                fileName = "conc_$idx.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1700000000000L + idx,
                expectedSize = 100L,
                state = if (idx <= 10) DriveJobState.FAILED else DriveJobState.QUEUED,
                reason = if (idx <= 10) "network_error" else null,
            )
        }
        jobs.forEach { jobStore.upsertJob(it) }
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        assertEquals(20, sched.snapshot().size)

        sched.removeAllFailed()
        sched.awaitActorIdle()
        assertTrue((1..10).all { jobStore.getJob("xhs:pconc#$it:main")?.state == DriveJobState.CANCELLED })
        assertTrue((11..20).all { jobStore.getJob("xhs:pconc#$it:main")?.state == DriveJobState.QUEUED })

        // Concurrency test: writer mutates queue while reader polls notificationSnapshot at high frequency
        val errorRef = java.util.concurrent.atomic.AtomicReference<Throwable?>(null)
        val done = AtomicBoolean(false)
        val reader = Thread {
            try {
                while (!done.get()) {
                    val snap = sched.notificationSnapshot
                    assertTrue(snap.totalCount >= 0)
                }
            } catch (t: Throwable) {
                errorRef.set(t)
            }
        }
        reader.start()
        try {
            for (round in 1..150) {
                val aid = "xhs:pconc_dyn#$round:main"
                sched.enqueue(
                    listOf(
                        DriveUploadJob(
                            assetId = aid,
                            mediaId = "${2000 + round}",
                            platform = "xhs",
                            postId = "pconc_dyn",
                            itemIndex = round,
                            role = "main",
                            fileName = "dyn_$round.jpg",
                            mimeType = "image/jpeg",
                            downloadedAt = 1700000000000L + round,
                            expectedSize = 100L,
                        ),
                    ),
                )
                if (round % 3 == 0) sched.cancel(aid)
            }
            sched.awaitActorIdle()
        } finally {
            done.set(true)
            reader.join(3000L)
        }
        assertEquals(null, errorRef.get())
    }

    @Test
    fun `enqueue dedupes identical assetId and notificationSummary counts per round`() = runBlocking {
        val payload = "hello-round".toByteArray()
        val md5 = md5Hex(payload)
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
        folderCache.putFolderId("f_media/xhs", "f_xhs", "f_media", "xhs")
        // 1. findByAssetId
        server.enqueue(MockResponse(code = 200, body = """{"files":[]}"""))
        // 2-4. verifyCached 3 levels
        repeat(3) {
            server.enqueue(MockResponse(code = 200, body = """{"id":"ok","trashed":false}"""))
        }
        // 6. resumable session init
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .addHeader("Location", server.url("/upload/r1").toString())
                .build(),
        )
        // 7. upload chunk
        server.enqueue(MockResponse(code = 200, body = """{"id":"drv_r1","md5Checksum":"$md5","size":"${payload.size}"}"""))

        val sched = makeScheduler(
            mapOf(
                "501" to ResolvedDriveSource(ByteArraySource(payload), payload.size.toLong(), "image/jpeg", "r1.jpg"),
            ),
        )
        val job1 = DriveUploadJob(
            assetId = "xhs:pr1#1:main",
            mediaId = "501",
            platform = "xhs",
            postId = "pr1",
            itemIndex = 1,
            role = "main",
            fileName = "r1.jpg",
            mimeType = "image/jpeg",
            downloadedAt = 1700000000000L,
            expectedSize = payload.size.toLong(),
        )
        sched.enqueue(listOf(job1))
        // Second enqueue of same assetId while active/done must not duplicate
        sched.enqueue(listOf(job1))
        waitUntil { jobStore.getJob("xhs:pr1#1:main")?.state == DriveJobState.DONE }
        sched.awaitActorIdle()
        assertEquals(1, sched.snapshot().size)
        assertEquals(1, sched.notificationSummary().totalCount)
        assertEquals(1, sched.notificationSummary().doneCount)
    }

    // ---- build 110: native posts JSON task ----

    private fun mediaJob(assetId: String, postId: String = "p2"): DriveUploadJob = DriveUploadJob(
        assetId = assetId,
        mediaId = "9${assetId.hashCode()}",
        platform = "xhs",
        postId = postId,
        itemIndex = assetId.substringAfter('#').substringBefore(':').toInt(),
        role = "main",
        fileName = "a.jpg",
        mimeType = "image/jpeg",
        downloadedAt = 1700000000000L,
        expectedSize = 100L,
    )

    @Test
    fun `post json task is queued natively once every file of the post is done`() = runBlocking {
        val sched = makeScheduler(emptyMap(), postJsonBuilder = { _, _ -> """{"schema":1}""" })
        sched.pauseQueue("user")
        val j1 = mediaJob("xhs:p2#1:main")
        val j2 = mediaJob("xhs:p2#2:main")
        jobStore.upsertJob(j1)
        jobStore.upsertJob(j2)
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        assertEquals(2, sched.snapshot().size)

        sched.send(DriveSchedulerEvent.WorkerFinished(j1.assetId, DriveJobState.DONE, driveFileId = "d1"))
        sched.awaitActorIdle()
        assertEquals(DriveJobState.DONE, jobStore.getJob(j1.assetId)?.state)
        // One of two files done: no post task yet.
        assertNull(jobStore.getJob("post:xhs:p2"))

        sched.send(DriveSchedulerEvent.WorkerFinished(j2.assetId, DriveJobState.DONE, driveFileId = "d2"))
        sched.awaitActorIdle()
        sched.awaitActorIdle()
        val postJob = jobStore.getJob("post:xhs:p2")!!
        assertEquals("post", postJob.kind)
        assertEquals("post", postJob.role)
        // De-duplicated by postKey even when the completion fires again.
        sched.send(DriveSchedulerEvent.WorkerFinished(j2.assetId, DriveJobState.DONE, driveFileId = "d2"))
        sched.awaitActorIdle()
        sched.awaitActorIdle()
        assertEquals(1, sched.snapshot().count { it.kind == "post" })
    }

    @Test
    fun `post json task uploads the natively built body without any media`() = runBlocking {
        val json = """{"schema":1,"platform":"xhs","postId":"p3"}"""
        val bodyMd5 = md5Hex(json.toByteArray())
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/posts", "f_posts", "f_root", "posts")
        // 1. findPostByPostKey -> not on Drive yet
        server.enqueue(MockResponse(code = 200, body = """{"files":[]}"""))
        // 2/3. verifyCached on the two cached folders
        server.enqueue(MockResponse(code = 200, body = """{"id":"f_root","trashed":false}"""))
        server.enqueue(MockResponse(code = 200, body = """{"id":"f_posts","trashed":false}"""))
        // 4. resumable session init
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .addHeader("Location", server.url("/upload/post1").toString())
                .build(),
        )
        // 5. chunk upload
        server.enqueue(
            MockResponse(
                code = 200,
                body = """{"id":"drv_post","md5Checksum":"$bodyMd5","size":"${json.toByteArray().size}"}""",
            ),
        )

        val sched = makeScheduler(emptyMap(), postJsonBuilder = { _, _ -> json })
        jobStore.upsertJob(mediaJob("xhs:p3#1:main", postId = "p3").copy(state = DriveJobState.DONE, driveFileId = "d1"))
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        assertEquals(1, sched.snapshot().size)

        val queued = sched.enqueuePostJson("xhs", "p3", "content_changed")
        assertTrue(queued)
        waitUntil { jobStore.getJob("post:xhs:p3")?.state == DriveJobState.DONE }
        val postJob = jobStore.getJob("post:xhs:p3")!!
        assertEquals("drv_post", postJob.driveFileId)
        assertEquals(bodyMd5, postJob.md5)
    }

    @Test
    fun `enqueuePostJson is refused when nothing of the post is backed up`() = runBlocking {
        val sched = makeScheduler(emptyMap(), postJsonBuilder = { _, _ -> """{"schema":1}""" })
        sched.pauseQueue("user")
        assertTrue(!sched.enqueuePostJson("xhs", "p404", "complete"))
        assertNull(jobStore.getJob("post:xhs:p404"))
    }

    // ---- build 111: cloud-missing re-backup must not reuse the stale session ----

    @Test
    fun `cloud missing re-backup drops stale session and uploads a fresh file`() = runBlocking {
        val bytes = ByteArray(300) { 9 }
        val md5 = md5Hex(bytes)
        val staleSession = server.url("/upload/session/stale").toString()
        folderCache.putFolderId("root/EasySave", "f_root", "root", "EasySave")
        folderCache.putFolderId("f_root/media", "f_media", "f_root", "media")
        folderCache.putFolderId("f_media/xhs", "f_xhs", "f_media", "xhs")

        val sched = makeScheduler(
            mapOf("13" to ResolvedDriveSource(ByteArraySource(bytes), 300L, "image/jpeg", "c.jpg")),
        )
        // A previously completed upload whose Drive file got trashed later: the
        // job still carries the finished sessionUri + driveFileId.
        jobStore.upsertJob(
            mediaJob("xhs:pm#1:main", postId = "pm").copy(
                mediaId = "13",
                expectedSize = 300L,
                state = DriveJobState.DONE,
                driveFileId = "drv_trashed",
                sessionUri = staleSession,
            ),
        )
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        assertEquals(1, sched.snapshot().size)

        // Reconciler flips DONE -> CLOUD_MISSING: the stale session and Drive id
        // must both be cleared.
        sched.markJobState("xhs:pm#1:main", DriveJobState.CLOUD_MISSING, "cloud_missing", null)
        val marked = jobStore.getJob("xhs:pm#1:main")!!
        assertEquals(DriveJobState.CLOUD_MISSING, marked.state)
        assertNull(marked.sessionUri)
        assertNull(marked.driveFileId)

        // All responses the re-backup worker needs, queued BEFORE the re-queue.
        // 1. findByAssetId -> the trashed file is not returned
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        // 2-4. verifyCached on the 3 cached folder levels
        repeat(3) {
            server.enqueue(MockResponse.Builder().code(200).body("""{"id":"ok","trashed":false}""").build())
        }
        // 6. fresh session init (new file, POST)
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .addHeader("Location", server.url("/upload/session/fresh2").toString())
                .build(),
        )
        // 7. single chunk completes into a brand-new file
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_new","md5Checksum":"$md5","size":"300"}""")
                .build(),
        )

        assertEquals(1, sched.rebackupMissing("xhs", "pm"))
        waitUntil { jobStore.getJob("xhs:pm#1:main")?.state == DriveJobState.DONE }
        val saved = jobStore.getJob("xhs:pm#1:main")!!
        assertEquals("drv_new", saved.driveFileId)
        assertEquals(DriveJobState.DONE, saved.state)

        // The stale session must never be probed: no request hits its URL.
        var sawStaleProbe = false
        repeat(server.requestCount) {
            val req = server.takeRequest()
            if (req.url.encodedPath.endsWith("session/stale")) sawStaleProbe = true
        }
        assertTrue(!sawStaleProbe)
    }

    @Test
    fun `retry and rebackupMissing keep the job queued without any session`() = runBlocking {
        val bytes = ByteArray(64) { 5 }
        val sched = makeScheduler(
            mapOf("14" to ResolvedDriveSource(ByteArraySource(bytes), 64L, "image/jpeg", "d.jpg")),
        )
        sched.pauseQueue("user")
        jobStore.upsertJob(
            mediaJob("xhs:pr#1:main", postId = "pr").copy(
                mediaId = "14",
                expectedSize = 64L,
                state = DriveJobState.FAILED,
                reason = "md5_mismatch",
                sessionUri = server.url("/upload/session/fail1").toString(),
            ),
        )
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()
        assertEquals(1, sched.snapshot().size)

        sched.retry("xhs:pr#1:main")
        sched.awaitActorIdle()
        val queued = jobStore.getJob("xhs:pr#1:main")!!
        assertEquals(DriveJobState.QUEUED, queued.state)
        assertNull(queued.sessionUri)
        assertNull(queued.driveFileId)
        // Queue is paused: no request went out.
        assertEquals(0, server.requestCount)
    }

    @Test
    fun `restoreFromStore retains cloud missing jobs for locally deleted files`() = runBlocking {
        val sched = DriveUploadScheduler(
            jobStore = jobStore,
            folderCache = folderCache,
            apiClient = DriveApiClient(
                apiBaseUrl = server.url("/"),
                uploadBaseUrl = server.url("/upload"),
            ),
            tokenProvider = object : DriveTokenProvider {
                override suspend fun getAccessToken() = "tok"
                override suspend fun refreshAccessToken(failedToken: String) = "tok"
            },
            mediaResolver = { null },
            networkChecker = object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = true
            },
            scope = scope,
        )
        sched.pauseQueue("user")
        jobStore.upsertJob(
            mediaJob("xhs:p_local_del#1:main", postId = "p_local_del").copy(
                state = DriveJobState.CLOUD_MISSING,
                reason = "cloud_missing",
                localDeletedAt = 1_700_000_000_000L,
            ),
        )
        jobStore.upsertJob(
            mediaJob("xhs:p_hist_deleted#1:main", postId = "p_hist_deleted").copy(
                state = DriveJobState.CLOUD_MISSING,
                reason = "cloud_missing",
            ),
        )
        jobStore.upsertJob(
            mediaJob("xhs:p_keep#1:main", postId = "p_keep").copy(
                state = DriveJobState.CLOUD_MISSING,
                reason = "cloud_missing",
            ),
        )

        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()

        assertEquals(DriveJobState.CLOUD_MISSING, jobStore.getJob("xhs:p_local_del#1:main")?.state)
        assertEquals(DriveJobState.CLOUD_MISSING, jobStore.getJob("xhs:p_hist_deleted#1:main")?.state)
        assertEquals(DriveJobState.CLOUD_MISSING, jobStore.getJob("xhs:p_keep#1:main")?.state)
    }

    @Test
    fun `removing a cloud missing job hides it and re-backup shows it again`() = runBlocking {
        val sched = makeScheduler(
            mapOf("13" to ResolvedDriveSource(ByteArraySource(ByteArray(3)), 3L, "image/jpeg", "c.jpg")),
        )
        val missing = mediaJob("xhs:gone#1:main", postId = "gone").copy(
            mediaId = "13", state = DriveJobState.CLOUD_MISSING, reason = "cloud_missing",
        )
        val lost = mediaJob("xhs:lost#1:main", postId = "lost").copy(
            mediaId = "99", state = DriveJobState.CLOUD_MISSING, reason = "cloud_missing",
        )
        jobStore.upsertJob(missing)
        jobStore.upsertJob(lost)
        sched.pauseQueue("user")
        sched.send(DriveSchedulerEvent.Restore)
        sched.awaitActorIdle()

        sched.cancel(missing.assetId)
        sched.awaitActorIdle()
        val hidden = jobStore.getJob(missing.assetId)!!
        assertTrue(hidden.queueHidden)
        // Only the queue forgets it: the badge still says that the backup is missing.
        assertEquals(DriveJobState.CLOUD_MISSING, hidden.state)

        assertEquals(1, sched.rebackupMissing("xhs", "gone"))
        val again = jobStore.getJob(missing.assetId)!!
        assertEquals(DriveJobState.QUEUED, again.state)
        assertEquals(false, again.queueHidden)

        // Neither on the device nor in the cloud: it stays, and can be removed.
        assertEquals(0, sched.rebackupMissing("xhs", "lost"))
        assertEquals(1, sched.countCloudMissing("xhs", "lost"))
        sched.cancel(lost.assetId)
        sched.awaitActorIdle()
        assertTrue(jobStore.getJob(lost.assetId)!!.queueHidden)
    }
}
