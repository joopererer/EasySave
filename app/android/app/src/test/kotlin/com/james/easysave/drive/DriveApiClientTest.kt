package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.withTimeout
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.SocketEffect
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class DriveApiClientTest {

    private class InMemoryDriveSessionStore : DriveSessionStore {
        private val map = LinkedHashMap<String, DriveUploadSession>()
        override fun upsert(session: DriveUploadSession) {
            map[session.uploadId] = session
        }

        override fun get(uploadId: String): DriveUploadSession? = map[uploadId]

        override fun getLatest(): DriveUploadSession? =
            map.values.maxByOrNull { it.updatedAt }
    }

    private class InMemoryDriveFolderCache : DriveFolderCache {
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

    private lateinit var server: MockWebServer
    private lateinit var store: InMemoryDriveSessionStore
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        store = InMemoryDriveSessionStore()
        tempDir = Files.createTempDirectory("drive_test_").toFile()
    }

    @After
    fun tearDown() {
        tempDir.deleteRecursively()
        try {
            server.close()
        } catch (_: Throwable) {
        }
    }

    private fun createClient(chunkSizeBytes: Long = 1024L): DriveApiClient {
        val base = server.url("/")
        val uploadBase = server.url("/upload")
        return DriveApiClient(
            apiBaseUrl = base,
            uploadBaseUrl = uploadBase,
            chunkSizeBytes = chunkSizeBytes,
        )
    }

    private fun writeTempFile(name: String, sizeBytes: Int): File {
        val file = File(tempDir, name)
        val data = ByteArray(sizeBytes) { i -> ((i * 31 + 7) and 0xFF).toByte() }
        file.writeBytes(data)
        return file
    }

    @Test
    fun `cloud deletion trashes all matching files across pages`() = runBlocking {
        val token = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "token"
            override suspend fun refreshAccessToken(failedToken: String) = "token"
        }
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"main"}],"nextPageToken":"next"}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"thumb"}]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("{}").build())
        server.enqueue(MockResponse.Builder().code(410).build())
        assertEquals(1, createClient().trashByAssetId("x:42#1:main", token))
        assertEquals("GET", server.takeRequest().method)
        assertTrue(server.takeRequest().url.queryParameter("pageToken") == "next")
        for (id in listOf("main", "thumb")) {
            val request = server.takeRequest()
            assertEquals("PATCH", request.method)
            assertTrue(request.url.encodedPath.endsWith("/files/$id"))
            assertEquals("""{"trashed":true}""", request.body?.utf8())
        }
    }

    @Test
    fun `cloud deletion uses the post key for whole-post JSON`() = runBlocking {
        val token = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "token"
            override suspend fun refreshAccessToken(failedToken: String) = "token"
        }
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[{"id":"post-json"}]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("{}").build())

        assertEquals(1, createClient().trashByAssetId("post:x:42", token))
        val query = server.takeRequest().url.queryParameter("q").orEmpty()
        assertTrue(query.contains("key='postKey' and value='x:42'"))
        assertTrue(query.contains("key='kind' and value='post'"))
        assertEquals("/drive/v3/files/post-json", server.takeRequest().url.encodedPath)
    }

    @Test
    fun `new media uploads to the platform while a month move is in flight`() = runBlocking {
        val token = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "token"
            override suspend fun refreshAccessToken(failedToken: String) = "token"
        }
        val cache = InMemoryDriveFolderCache()
        cache.putFolderId("root/EasySave", "root-id", "root", "EasySave")
        cache.putFolderId("root-id/media", "media-id", "root-id", "media")
        val moveStarted = CompletableDeferred<Unit>()
        val uploadFinished = CompletableDeferred<Unit>()
        val migrationApi = DriveApiClient(
            apiBaseUrl = server.url("/"),
            client = OkHttpClient.Builder().addInterceptor { chain ->
                if (chain.request().method == "PATCH") {
                    moveStarted.complete(Unit)
                    runBlocking { withTimeout(10_000) { uploadFinished.await() } }
                }
                chain.proceed(chain.request())
            }.build(),
        )
        for (body in listOf(
            """{"files":[{"id":"root-id"}]}""", """{"files":[{"id":"media-id"}]}""",
            """{"files":[{"id":"platform"}]}""", """{"files":[{"id":"month","name":"2026-11"}]}""",
            """{"files":[{"id":"old"}]}""", "{}", """{"files":[]}""", """{"files":[]}""",
        )) server.enqueue(MockResponse.Builder().code(200).body(body).build())
        server.enqueue(MockResponse.Builder().code(204).build())
        repeat(3) { server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build()) }
        val migration = async(Dispatchers.IO) { DriveLayoutMigration(migrationApi, token, cache).run() }
        withTimeout(10_000) { moveStarted.await() }
        MockWebServer().use { upload ->
            upload.start()
            val file = writeTempFile("new.jpg", 32)
            val md5 = DriveApiClient.computeFileMd5(file)
            upload.enqueue(MockResponse.Builder().code(200)
                .addHeader("Location", upload.url("/upload/session").toString()).build())
            upload.enqueue(MockResponse.Builder().code(200)
                .body("""{"id":"new","md5Checksum":"$md5","size":"32"}""").build())
            val api = DriveApiClient(apiBaseUrl = upload.url("/"), uploadBaseUrl = upload.url("/upload"))
            try {
                val destination = api.ensureMediaFolderPath("xhs", token, cache)
                assertEquals("platform", destination)
                val result = api.uploadFileResumable(
                    "new-upload", file, "new.jpg", "image/jpeg", destination, "xhs:new#1:main", token,
                )
                assertEquals("new", result.driveFileId)
                assertTrue(upload.takeRequest().body?.utf8()?.contains("\"platform\"") == true)
            } finally {
                uploadFinished.complete(Unit)
            }
        }
        assertTrue(migration.await())
    }

    @Test
    fun `chunk boundary upload splits into exact chunks and verifies md5`() = runBlocking {
        // 2500 bytes with 1024-byte chunk -> 3 chunks: 0-1023, 1024-2047, 2048-2499
        val file = writeTempFile("boundary.bin", 2500)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/1").toString()

        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .addHeader("Location", sessionUrl)
                .build(),
        )
        server.enqueue(
            MockResponse.Builder()
                .code(308)
                .addHeader("Range", "bytes=0-1023")
                .build(),
        )
        server.enqueue(
            MockResponse.Builder()
                .code(308)
                .addHeader("Range", "bytes=0-2047")
                .build(),
        )
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_123","md5Checksum":"$localMd5","size":"2500"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_boundary",
            file = file,
            fileName = "boundary.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = "xhs:post1#1",
            tokenProvider = tokenProvider,
            store = store,
        )

        assertEquals("drv_123", result.driveFileId)
        assertEquals(localMd5, result.md5Checksum)
        assertEquals(2500L, result.uploadedBytes)

        val initReq = server.takeRequest()
        assertEquals("POST", initReq.method)
        assertTrue(initReq.body?.utf8()?.contains("xhs:post1#1") == true)

        val req1 = server.takeRequest()
        assertEquals("bytes 0-1023/2500", req1.headers["Content-Range"])
        assertEquals(1024L, req1.bodySize)

        val req2 = server.takeRequest()
        assertEquals("bytes 1024-2047/2500", req2.headers["Content-Range"])
        assertEquals(1024L, req2.bodySize)

        val req3 = server.takeRequest()
        assertEquals("bytes 2048-2499/2500", req3.headers["Content-Range"])
        assertEquals(452L, req3.bodySize)

        val saved = store.get("up_boundary")
        assertNotNull(saved)
        assertEquals(DriveUploadState.COMPLETED, saved!!.state)
    }

    @Test
    fun `resume queries offset with Content-Range bytes star and parses 308 Range header`() = runBlocking {
        val file = writeTempFile("resume.bin", 2048)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/resume").toString()

        store.upsert(
            DriveUploadSession(
                uploadId = "up_resume",
                localPath = file.absolutePath,
                fileName = "resume.bin",
                mimeType = "application/octet-stream",
                folderId = "fld_1",
                assetId = null,
                fileSize = 2048L,
                localMd5 = localMd5,
                sessionUri = sessionUrl,
                uploadedBytes = 1024L,
                state = DriveUploadState.RUNNING,
            ),
        )

        // Probe returns 308 with Range: bytes=0-1023 -> next offset 1024
        server.enqueue(
            MockResponse.Builder()
                .code(308)
                .addHeader("Range", "bytes=0-1023")
                .build(),
        )
        // Remaining chunk 1024-2047 completes upload
        server.enqueue(
            MockResponse.Builder()
                .code(201)
                .body("""{"id":"drv_resumed","md5Checksum":"$localMd5","size":"2048"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_resume",
            file = file,
            fileName = "resume.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = null,
            tokenProvider = tokenProvider,
            store = store,
        )

        assertEquals("drv_resumed", result.driveFileId)

        val probeReq = server.takeRequest()
        assertEquals("PUT", probeReq.method)
        assertEquals("bytes */2048", probeReq.headers["Content-Range"])
        assertEquals(0L, probeReq.bodySize)

        val putReq = server.takeRequest()
        assertEquals("bytes 1024-2047/2048", putReq.headers["Content-Range"])
        assertEquals(1024L, putReq.bodySize)
    }

    @Test
    fun `expired session 404 or 410 recreates session and uploads from zero`() = runBlocking {
        val file = writeTempFile("expired.bin", 1000)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val oldSession = server.url("/upload/session/old").toString()
        val newSession = server.url("/upload/session/new").toString()

        store.upsert(
            DriveUploadSession(
                uploadId = "up_expired",
                localPath = file.absolutePath,
                fileName = "expired.bin",
                mimeType = "application/octet-stream",
                folderId = "fld_1",
                assetId = null,
                fileSize = 1000L,
                localMd5 = localMd5,
                sessionUri = oldSession,
                uploadedBytes = 512L,
                state = DriveUploadState.RUNNING,
            ),
        )

        // Probe returns 410 Gone
        server.enqueue(MockResponse.Builder().code(410).build())
        // New session init
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", newSession).build())
        // Full upload succeeds
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_new","md5Checksum":"$localMd5","size":"1000"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val result = createClient(chunkSizeBytes = 2048L).uploadFileResumable(
            uploadId = "up_expired",
            file = file,
            fileName = "expired.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = null,
            tokenProvider = tokenProvider,
            store = store,
        )

        assertEquals("drv_new", result.driveFileId)
        assertEquals(newSession, store.get("up_expired")?.sessionUri)
    }

    @Test
    fun `md5 mismatch fails upload and marks store failed`() = runBlocking {
        val file = writeTempFile("badmd5.bin", 500)
        val sessionUrl = server.url("/upload/session/md5").toString()

        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_bad","md5Checksum":"00000000000000000000000000000000","size":"500"}""")
                .build(),
        )
        server.enqueue(MockResponse.Builder().code(204).build()) // DELETE drv_bad

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        try {
            createClient(chunkSizeBytes = 1024L).uploadFileResumable(
                uploadId = "up_md5",
                file = file,
                fileName = "badmd5.bin",
                mimeType = "application/octet-stream",
                folderId = "fld_1",
                assetId = null,
                tokenProvider = tokenProvider,
                store = store,
            )
            fail("Expected DriveApiException for md5_mismatch")
        } catch (e: DriveApiException) {
            assertEquals("md5_mismatch", e.code)
        }

        assertEquals(DriveUploadState.FAILED, store.get("up_md5")?.state)
    }

    @Test
    fun `401 refreshes token once and retries request`() = runBlocking {
        val file = writeTempFile("authretry.bin", 300)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/auth").toString()

        // First init returns 401 -> refresh token -> retry init returns 200
        server.enqueue(MockResponse.Builder().code(401).build())
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_auth_ok","md5Checksum":"$localMd5","size":"300"}""")
                .build(),
        )

        val refreshCount = AtomicInteger(0)
        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "expired_tok"
            override suspend fun refreshAccessToken(failedToken: String): String {
                refreshCount.incrementAndGet()
                return "fresh_tok"
            }
        }

        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_auth",
            file = file,
            fileName = "authretry.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = null,
            tokenProvider = tokenProvider,
            store = store,
        )

        assertEquals("drv_auth_ok", result.driveFileId)
        assertEquals(1, refreshCount.get())

        val req1 = server.takeRequest()
        assertEquals("Bearer expired_tok", req1.headers["Authorization"])
        val req2 = server.takeRequest()
        assertEquals("Bearer fresh_tok", req2.headers["Authorization"])
    }

    @Test
    fun `network error enters waiting_network and resumes via offset probe on recovery`() = runBlocking {
        val file = writeTempFile("netwait.bin", 2048)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/netwait").toString()

        // 1. Session init succeeds
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        // 2. First chunk succeeds (0-1023)
        server.enqueue(MockResponse.Builder().code(308).addHeader("Range", "bytes=0-1023").build())
        // 3. Second chunk drops socket (IOException) while network is not validated
        server.enqueue(
            MockResponse.Builder()
                .onResponseStart(SocketEffect.CloseSocket())
                .build(),
        )
        // 4. After network recovers: offset probe returns 308 Range: bytes=0-1023
        server.enqueue(MockResponse.Builder().code(308).addHeader("Range", "bytes=0-1023").build())
        // 5. Second chunk succeeds (1024-2047)
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_net_ok","md5Checksum":"$localMd5","size":"2048"}""")
                .build(),
        )

        val validated = AtomicBoolean(true)
        val statesSeen = mutableListOf<DriveUploadState>()
        val checker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated(): Boolean = validated.get()
        }
        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        // Flip network offline right after first chunk completes
        var chunkCount = 0
        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_netwait",
            file = file,
            fileName = "netwait.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = null,
            tokenProvider = tokenProvider,
            store = store,
            networkChecker = checker,
            waitForNetwork = {
                assertEquals(DriveUploadState.WAITING_NETWORK, store.get("up_netwait")?.state)
                validated.set(true)
            },
            backoffSeconds = listOf(0L, 0L),
            onProgress = { _, _, _, _ ->
                chunkCount++
                if (chunkCount == 1) {
                    validated.set(false)
                }
            },
            onStateChanged = { state, _, _ ->
                statesSeen.add(state)
            },
        )

        assertEquals("drv_net_ok", result.driveFileId)
        assertTrue(statesSeen.contains(DriveUploadState.WAITING_NETWORK))
        assertEquals(DriveUploadState.COMPLETED, store.get("up_netwait")?.state)

        // Verify requests: POST init, PUT chunk0, PUT chunk1 (dropped), PUT probe (bytes */2048), PUT chunk1
        assertEquals("POST", server.takeRequest().method)
        assertEquals("bytes 0-1023/2048", server.takeRequest().headers["Content-Range"])
        server.takeRequest() // dropped chunk1
        val probeReq = server.takeRequest()
        assertEquals("bytes */2048", probeReq.headers["Content-Range"])
        val resumedReq = server.takeRequest()
        assertEquals("bytes 1024-2047/2048", resumedReq.headers["Content-Range"])
    }

    @Test
    fun `multi-chunk resume after interruption uploads remaining chunks at exact offsets`() = runBlocking {
        // 3000 bytes with 1024-byte chunks -> 3 chunks: 0-1023, 1024-2047, 2048-2999
        val file = writeTempFile("multichunk.bin", 3000)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/multichunk").toString()

        store.upsert(
            DriveUploadSession(
                uploadId = "up_multichunk",
                localPath = file.absolutePath,
                fileName = "multichunk.bin",
                mimeType = "application/octet-stream",
                folderId = "fld_1",
                assetId = null,
                fileSize = 3000L,
                localMd5 = localMd5,
                sessionUri = sessionUrl,
                uploadedBytes = 1024L,
                state = DriveUploadState.RUNNING,
            ),
        )

        // Probe returns 308 with Range: bytes=0-1023 -> resume at 1024
        server.enqueue(MockResponse.Builder().code(308).addHeader("Range", "bytes=0-1023").build())
        // Chunk 2 (1024-2047) -> 308
        server.enqueue(MockResponse.Builder().code(308).addHeader("Range", "bytes=0-2047").build())
        // Chunk 3 (2048-2999) -> 200
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_multi","md5Checksum":"$localMd5","size":"3000"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_multichunk",
            file = file,
            fileName = "multichunk.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = null,
            tokenProvider = tokenProvider,
            store = store,
        )

        assertEquals("drv_multi", result.driveFileId)
        assertEquals(3000L, result.uploadedBytes)

        assertEquals("bytes */3000", server.takeRequest().headers["Content-Range"])
        val c2 = server.takeRequest()
        assertEquals("bytes 1024-2047/3000", c2.headers["Content-Range"])
        assertEquals(1024L, c2.bodySize)
        val c3 = server.takeRequest()
        assertEquals("bytes 2048-2999/3000", c3.headers["Content-Range"])
        assertEquals(952L, c3.bodySize)
    }

    @Test
    fun `folder cache 404 or trashed reuses existing non-trashed folder without duplicating`() = runBlocking {
        val folderCache = InMemoryDriveFolderCache()
        folderCache.putFolderId("root/EasySave", "stale_404_id", "root", "EasySave")

        // 1. Verify cached folder returns 404 -> cache invalidated -> search finds existing folder
        server.enqueue(MockResponse.Builder().code(404).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"files":[{"id":"existing_ok_id","name":"EasySave"}]}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val resolved1 = createClient().ensureFolder(
            folderName = "EasySave",
            tokenProvider = tokenProvider,
            parentId = null,
            folderCache = folderCache,
            verifyCached = true,
        )
        assertEquals("existing_ok_id", resolved1)
        assertEquals("existing_ok_id", folderCache.getFolderId("root/EasySave"))

        // 2. Cached folder is trashed=true -> cache invalidated -> search returns empty -> creates new folder
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"existing_ok_id","trashed":true}""")
                .build(),
        )
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"id":"recreated_id"}""").build())

        val resolved2 = createClient().ensureFolder(
            folderName = "EasySave",
            tokenProvider = tokenProvider,
            parentId = null,
            folderCache = folderCache,
            verifyCached = true,
        )
        assertEquals("recreated_id", resolved2)
        assertEquals("recreated_id", folderCache.getFolderId("root/EasySave"))
    }

    @Test
    fun `upload recovers when cached parent folder returns 404 on session init`() = runBlocking {
        val file = writeTempFile("folder_recover.bin", 400)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/rec").toString()

        // 1. session_init on stale folder returns 404
        server.enqueue(MockResponse.Builder().code(404).build())
        // 2. session_init on recovered folder succeeds
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        // 3. chunk upload succeeds
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_rec","md5Checksum":"$localMd5","size":"400"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val props = DriveApiClient.buildMediaAppProperties("xhs", "p123", 2)
        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_rec",
            file = file,
            fileName = "p123_2.jpg",
            mimeType = "image/jpeg",
            folderId = "stale_folder",
            assetId = "xhs:p123#2",
            tokenProvider = tokenProvider,
            store = store,
            appProperties = props,
            folderRecovery = { "recovered_folder" },
        )

        assertEquals("drv_rec", result.driveFileId)
        assertEquals("recovered_folder", store.get("up_rec")?.folderId)

        server.takeRequest() // 404 init
        val initReq2 = server.takeRequest()
        val body2 = initReq2.body?.utf8().orEmpty()
        assertTrue(body2.contains("recovered_folder"))
        assertTrue(body2.contains("\"kind\":\"media\""))
        assertTrue(body2.contains("\"schema\":\"1\""))
    }

    @Test
    fun `getStorageQuota parses limit and usage from about get`() = runBlocking {
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"storageQuota":{"limit":"16106127360","usage":"2147483648","usageInDrive":"1073741824","usageInDriveTrash":"0"}}""")
                .build(),
        )
        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val quota = createClient().getStorageQuota(tokenProvider)
        assertEquals(16106127360L, quota.limitBytes)
        assertEquals(2147483648L, quota.usageBytes)
        assertEquals(1073741824L, quota.usageInDriveBytes)
        assertEquals(0L, quota.usageInDriveTrashBytes)
    }

    @Test
    fun `token memory cache reuses valid token and refreshes near expiry or on 401`() = runBlocking {
        val nowMs = AtomicLong(1_000_000L)
        val cache = DriveTokenCache(
            ttlMs = 3_600_000L, // 60 min
            refreshMarginMs = 300_000L, // 5 min
            clockMs = { nowMs.get() },
        )
        val fetchCount = AtomicInteger(0)
        val provider = CachedDriveTokenProvider(
            cache = cache,
            fetcher = {
                val n = fetchCount.incrementAndGet()
                "token_$n"
            },
        )

        // First call fetches token_1
        assertEquals("token_1", provider.getAccessToken())
        assertEquals(1, fetchCount.get())

        // 50 minutes later (10 min remaining > 5 min margin): reuses token_1
        nowMs.addAndGet(50 * 60_000L)
        assertEquals("token_1", provider.getAccessToken())
        assertEquals(1, fetchCount.get())

        // 6 minutes later (4 min remaining < 5 min margin): refreshes to token_2
        nowMs.addAndGet(6 * 60_000L)
        assertEquals("token_2", provider.getAccessToken())
        assertEquals(2, fetchCount.get())

        // Explicit 401 refresh invalidates and fetches token_3 once
        assertEquals("token_3", provider.refreshAccessToken("token_2"))
        assertEquals(3, fetchCount.get())
        assertNotNull(cache.getIfValid())

        cache.invalidate()
        assertNull(cache.getIfValid())
    }

    @Test
    fun `401 clears failed token before calling authorize so stale token recovers in one 401`() = runBlocking {
        val file = writeTempFile("clear_order.bin", 200)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val sessionUrl = server.url("/upload/session/clearorder").toString()

        // 1. session_init with stale_tok returns 401
        server.enqueue(MockResponse.Builder().code(401).build())
        // 2. Retry session_init with fresh_tok returns 200
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        // 3. chunk_put succeeds
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_clear_ok","md5Checksum":"$localMd5","size":"200"}""")
                .build(),
        )

        val cleared = AtomicBoolean(false)
        val events = mutableListOf<String>()
        val cache = DriveTokenCache()
        val provider = CachedDriveTokenProvider(
            cache = cache,
            fetcher = {
                events.add("authorize")
                if (!cleared.get()) "stale_tok" else "fresh_tok"
            },
            clearToken = { failed ->
                assertEquals("stale_tok", failed)
                events.add("clearToken")
                cleared.set(true)
            },
        )

        val res = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_clear",
            file = file,
            fileName = "clear.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = "xhs:p1#1:main",
            tokenProvider = provider,
            store = store,
        )

        assertEquals("drv_clear_ok", res.driveFileId)
        assertEquals(listOf("authorize", "clearToken", "authorize"), events)
    }

    @Test
    fun `ensureMediaFolderPath recreates hierarchy when cached EasySave root is trashed`() = runBlocking {
        val folderCache = InMemoryDriveFolderCache()
        folderCache.putFolderId("root/EasySave", "trashed_root", "root", "EasySave")
        folderCache.putFolderId("trashed_root/media", "old_media", "trashed_root", "media")
        folderCache.putFolderId("old_media/xhs", "old_xhs", "old_media", "xhs")
        folderCache.putFolderId("old_xhs/2026-11", "old_ym", "old_xhs", "2026-11")

        // 1. Verify cached root -> trashed=true
        server.enqueue(MockResponse.Builder().code(200).body("""{"id":"trashed_root","trashed":true}""").build())
        // 2. Search non-trashed EasySave -> empty
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        // 3. Create new EasySave root
        server.enqueue(MockResponse.Builder().code(200).body("""{"id":"new_root"}""").build())
        // 4. Search & create media under new_root
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"id":"new_media"}""").build())
        // 5. Search & create xhs under new_media
        server.enqueue(MockResponse.Builder().code(200).body("""{"files":[]}""").build())
        server.enqueue(MockResponse.Builder().code(200).body("""{"id":"new_xhs"}""").build())

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val leafId = createClient().ensureMediaFolderPath(
            platform = "xhs",
            tokenProvider = tokenProvider,
            folderCache = folderCache,
            verifyCached = true,
        )

        assertEquals("new_xhs", leafId)
        assertEquals("new_root", folderCache.getFolderId("root/EasySave"))
        assertEquals("new_xhs", folderCache.getFolderId("new_media/xhs"))
        assertEquals(7, server.requestCount)
    }

    @Test
    fun `layout migration resumes unmodified files and ignores files already at the platform level`() = runBlocking {
        val cache = InMemoryDriveFolderCache()
        cache.putFolderId("platform/2026-11", "month", "platform", "2026-11")
        val tokens = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "token"
            override suspend fun refreshAccessToken(failedToken: String) = "token"
        }
        fun reply(body: String, code: Int = 200) {
            server.enqueue(MockResponse.Builder().code(code).body(body).build())
        }
        fun begin(month: String) {
            reply("""{"files":[{"id":"root-id"}]}""")
            reply("""{"files":[{"id":"media-id"}]}""")
            reply("""{"files":[{"id":"platform"}]}""")
            reply(month)
        }
        fun remainingPlatforms() = repeat(3) { reply("""{"files":[]}""") }
        val month = """{"files":[{"id":"month","name":"2026-11"}]}"""
        val empty = """{"files":[]}"""
        val api = createClient()
        val migration = DriveLayoutMigration(api, tokens, cache)

        begin(month)
        reply("""{"files":[{"id":"a"},{"id":"b"}]}""")
        reply("{}")
        reply("{}", 400)
        remainingPlatforms()
        assertEquals(false, migration.run())
        assertEquals("month", cache.getFolderId("platform/2026-11"))

        // A new upload now resolves to the same parent that receives the old files.
        cache.putFolderId("root/EasySave", "root-id", "root", "EasySave")
        cache.putFolderId("root-id/media", "media-id", "root-id", "media")
        assertEquals("platform", api.ensureMediaFolderPath("xhs", tokens, cache))

        begin(month)
        reply("""{"files":[{"id":"b"}]}""")
        reply("{}")
        reply(empty)
        reply(empty)
        reply("", 204)
        remainingPlatforms()
        assertEquals(true, DriveLayoutMigration(api, tokens, cache).run())
        assertEquals(null, cache.getFolderId("platform/2026-11"))

        begin(empty)
        remainingPlatforms()
        assertEquals(true, migration.run())

        val requests = List(server.requestCount) { server.takeRequest() }
        val moves = requests.filter { it.method == "PATCH" }
        assertEquals(listOf("a", "b", "b"), moves.map { it.url.encodedPath.substringAfterLast('/') })
        assertEquals(listOf("platform"), moves.map { it.url.queryParameter("addParents") }.distinct())
        assertEquals(listOf("month"), moves.map { it.url.queryParameter("removeParents") }.distinct())
        assertEquals(listOf("{}"), moves.map { it.body?.utf8() }.distinct())
        assertEquals(1, requests.count { it.method == "DELETE" })
    }

    @Test
    fun `files update md5 mismatch does not delete existing Drive file`() = runBlocking {
        val file = writeTempFile("update_badmd5.bin", 500)
        val sessionUrl = server.url("/upload/session/update_md5").toString()

        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", sessionUrl).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_existing","md5Checksum":"00000000000000000000000000000000","size":"500"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        try {
            createClient(chunkSizeBytes = 1024L).uploadFileResumable(
                uploadId = "up_update_md5",
                file = file,
                fileName = "update_badmd5.bin",
                mimeType = "application/octet-stream",
                folderId = "fld_1",
                assetId = "xhs:p1#1:main",
                existingFileId = "drv_existing",
                tokenProvider = tokenProvider,
                store = store,
            )
            fail("Expected md5_mismatch DriveApiException")
        } catch (e: DriveApiException) {
            assertEquals("md5_mismatch", e.code)
        }

        assertEquals(2, server.requestCount)
        val req1 = server.takeRequest()
        val req2 = server.takeRequest()
        assertEquals("PATCH", req1.method)
        assertEquals("PUT", req2.method)
    }

    @Test
    fun `changes list requests removed fileId and file fields and follows page tokens`() = runBlocking {
        // Page 1: a file change with an appProperties payload + nextPageToken.
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """{"changes":[{"file":{"id":"d1","appProperties":{"assetId":"xhs:p1#1:main","kind":"media"},""" +
                        """"size":"10","trashed":false}}],"nextPageToken":"p2"}""",
                )
                .build(),
        )
        // Page 2: a permanently deleted file — only `fileId` + `removed`, no `file`.
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"changes":[{"removed":true,"fileId":"d2"}],"newStartPageToken":"tok_final"}""")
                .build(),
        )
        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val page = createClient().listChanges("p1", tokenProvider)

        assertEquals(2, page.changes.size)
        assertEquals("xhs:p1#1:main", page.changes[0].assetId)
        assertEquals(false, page.changes[0].removed)
        assertEquals(false, page.changes[0].trashed)
        assertEquals("d2", page.changes[1].fileId)
        assertEquals(true, page.changes[1].removed)
        assertEquals(true, page.changes[1].trashed) // removed counts as trashed/missing
        assertNull(page.changes[1].file)
        assertEquals("tok_final", page.newStartPageToken)

        val first = server.takeRequest()
        val second = server.takeRequest()
        val fields = first.url.queryParameter("fields") ?: ""
        assertTrue(fields.contains("removed"))
        assertTrue(fields.contains("fileId"))
        assertTrue(fields.contains("file(id,trashed,size,md5Checksum,modifiedTime,appProperties)"))
        assertTrue(fields.contains("nextPageToken"))
        assertTrue(fields.contains("newStartPageToken"))
        assertEquals("p1", first.url.queryParameter("pageToken"))
        assertEquals("p2", second.url.queryParameter("pageToken"))
    }

    @Test
    fun `trashByAssetId moves the matching Drive file to the trash`() = runBlocking {
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"files":[{"id":"drv_del_1","size":"123"}]}""")
                .build(),
        )
        server.enqueue(MockResponse.Builder().code(204).build())

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val trashed = createClient().trashByAssetId("xhs:p9#1:main", tokenProvider)
        assertEquals(1, trashed)
        val searchReq = server.takeRequest()
        val delReq = server.takeRequest()
        assertEquals("GET", searchReq.method)
        assertEquals("PATCH", delReq.method)
        assertEquals("""{"trashed":true}""", delReq.body?.utf8())
        assertTrue(delReq.url.encodedPath.contains("drv_del_1"))
    }

    @Test
    fun `completed stale session resolving to trashed file is discarded and re-uploaded`() = runBlocking {
        // build 111 real-device log: trashed=y -> re-queue -> NO session_init, a
        // direct offset_probe 200 -> md5 match -> (wrongly) done. The old session
        // had already completed, and its file sat in the trash.
        val file = writeTempFile("stale.bin", 300)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val staleSession = server.url("/upload/session/stale").toString()
        val freshSession = server.url("/upload/session/fresh").toString()

        // 1. offset probe on the stale session: 200 + the trashed file, md5 matches
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_trashed","md5Checksum":"$localMd5","size":"300","trashed":true}""")
                .build(),
        )
        // 2. fresh session init (POST, no existing file)
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .addHeader("Location", freshSession)
                .build(),
        )
        // 3. full upload of the single chunk completes into a non-trashed file
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_fresh","md5Checksum":"$localMd5","size":"300","trashed":false}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val result = createClient(chunkSizeBytes = 1024L).uploadSourceResumable(
            uploadId = "up_stale",
            source = FileUploadSource(file),
            sourceLabel = file.absolutePath,
            fileName = "stale.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = "xhs:p9#1:main",
            tokenProvider = tokenProvider,
            store = store,
            initialSessionUri = staleSession,
        )

        // Success must point at the freshly created file, never the trashed one.
        assertEquals("drv_fresh", result.driveFileId)
        assertEquals(localMd5, result.md5Checksum)

        val probeReq = server.takeRequest()
        assertEquals("PUT", probeReq.method)
        assertEquals("bytes */300", probeReq.headers["Content-Range"])
        assertTrue(probeReq.url.encodedPath.endsWith("session/stale"))

        val initReq = server.takeRequest()
        assertEquals("POST", initReq.method)
        // session_init creates a brand-new file (no PATCH of an existing id)
        assertEquals("/upload/drive/v3/files", initReq.url.encodedPath)
        assertTrue(initReq.body?.utf8()?.contains("xhs:p9#1:main") == true)

        val chunkReq = server.takeRequest()
        assertEquals("bytes 0-299/300", chunkReq.headers["Content-Range"])
        assertEquals(300L, chunkReq.bodySize)

        val saved = store.get("up_stale")
        assertNotNull(saved)
        assertEquals(DriveUploadState.COMPLETED, saved!!.state)
        assertEquals("drv_fresh", saved.driveFileId)
    }

    @Test
    fun `session store never resumes a completed session even without initialSessionUri`() = runBlocking {
        val file = writeTempFile("done.bin", 100)
        val localMd5 = DriveApiClient.computeFileMd5(file)
        val doneSession = server.url("/upload/session/done").toString()
        val freshSession = server.url("/upload/session/done_fresh").toString()

        store.upsert(
            DriveUploadSession(
                uploadId = "up_done",
                localPath = file.absolutePath,
                fileName = "done.bin",
                mimeType = "application/octet-stream",
                folderId = "fld_1",
                assetId = "xhs:p9#2:main",
                fileSize = 100L,
                localMd5 = localMd5,
                sessionUri = doneSession,
                uploadedBytes = 100L,
                state = DriveUploadState.COMPLETED,
                driveFileId = "drv_done",
            ),
        )

        // Only the fresh session init + chunk happen: no probe against the
        // completed session URL.
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .addHeader("Location", freshSession)
                .build(),
        )
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_done_2","md5Checksum":"$localMd5","size":"100"}""")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val result = createClient(chunkSizeBytes = 1024L).uploadFileResumable(
            uploadId = "up_done",
            file = file,
            fileName = "done.bin",
            mimeType = "application/octet-stream",
            folderId = "fld_1",
            assetId = "xhs:p9#2:main",
            tokenProvider = tokenProvider,
            store = store,
        )

        assertEquals("drv_done_2", result.driveFileId)
        // Request 1: fresh session init (POST /upload/drive/v3/files) — proves the
        // completed session URL was never probed.
        val initReq = server.takeRequest()
        assertEquals("POST", initReq.method)
        assertEquals("/upload/drive/v3/files", initReq.url.encodedPath)
        // Request 2: the single chunk goes to the fresh session URI.
        val chunkReq = server.takeRequest()
        assertTrue(chunkReq.url.encodedPath.endsWith("session/done_fresh"))
    }

    @Test
    fun `listPostFiles paginates kind=post and downloadFileText retries 401 and caps size`() = runBlocking {
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """
                    {
                      "nextPageToken": "page_2",
                      "files": [
                        {
                          "id": "post_drv_1",
                          "size": "120",
                          "md5Checksum": "aaa",
                          "modifiedTime": "2026-12-01T10:00:00.000Z",
                          "trashed": false,
                          "appProperties": {"kind": "post", "postKey": "xhs:111", "schema": "1"}
                        }
                      ]
                    }
                    """.trimIndent(),
                )
                .build(),
        )
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body(
                    """
                    {
                      "files": [
                        {
                          "id": "post_drv_2",
                          "size": "150",
                          "md5Checksum": "bbb",
                          "trashed": false,
                          "appProperties": {"kind": "post", "postKey": "instagram:222", "schema": "1"}
                        }
                      ]
                    }
                    """.trimIndent(),
                )
                .build(),
        )
        // downloadFileText: 401 -> refresh -> 200
        server.enqueue(MockResponse.Builder().code(401).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"schema":1,"platform":"xhs","postId":"111","files":[]}""")
                .build(),
        )
        // downloadFileText exceeding maxBytes fails cleanly
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("0123456789ABCDEF")
                .build(),
        )

        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }

        val client = createClient()
        val posts = client.listPostFiles(tokenProvider)
        assertEquals(2, posts.size)
        assertEquals("xhs:111", posts[0].assetId)
        assertEquals("post_drv_1", posts[0].fileId)
        assertEquals("2026-12-01T10:00:00.000Z", posts[0].modifiedTime)
        assertEquals("instagram:222", posts[1].assetId)

        val req1 = server.takeRequest()
        assertTrue(req1.url.queryParameter("q")?.contains("kind' and value='post'") == true)
        assertTrue(req1.url.queryParameter("fields")?.contains("modifiedTime") == true)
        val req2 = server.takeRequest()
        assertEquals("page_2", req2.url.queryParameter("pageToken"))

        val jsonText = client.downloadFileText("post_drv_1", tokenProvider)
        assertTrue(jsonText.contains(""""postId":"111""""))

        val dlReq1 = server.takeRequest()
        assertEquals("media", dlReq1.url.queryParameter("alt"))
        assertEquals("Bearer tok_1", dlReq1.headers["Authorization"])
        val dlReq2 = server.takeRequest()
        assertEquals("Bearer tok_2", dlReq2.headers["Authorization"])

        try {
            client.downloadFileText("post_drv_2", tokenProvider, maxBytes = 8L)
            fail("Expected file_too_large")
        } catch (e: DriveApiException) {
            assertEquals("file_too_large", e.code)
        }
    }

    @Test
    fun `getFileMetadata handles ok, trashed, 404, 401 refresh, 429 backoff, and 500`() = runBlocking {
        val tokenProvider = object : DriveTokenProvider {
            override suspend fun getAccessToken() = "tok_1"
            override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
        }
        val client = createClient()

        // 1. 401 then 200 ok
        server.enqueue(MockResponse.Builder().code(401).build())
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_1","trashed":false,"size":"2048","md5Checksum":"AbCdEf0123456789"}""")
                .build(),
        )
        val okRes = client.getFileMetadata("drv_1", tokenProvider)
        assertEquals("ok", okRes.status)
        assertEquals("drv_1", okRes.id)
        assertEquals(2048L, okRes.size)
        assertEquals("AbCdEf0123456789", okRes.md5Checksum)

        // 2. trashed = true
        server.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"id":"drv_trash","trashed":true}""")
                .build(),
        )
        val trashedRes = client.getFileMetadata("drv_trash", tokenProvider)
        assertEquals("cloud_trashed", trashedRes.status)

        // 3. 404 not found
        server.enqueue(MockResponse.Builder().code(404).build())
        val notFoundRes = client.getFileMetadata("drv_missing", tokenProvider)
        assertEquals("cloud_not_found", notFoundRes.status)

        // 4. 429 rate-limit backoff then 500 error
        server.enqueue(MockResponse.Builder().code(429).build())
        server.enqueue(MockResponse.Builder().code(500).build())
        val errRes = client.getFileMetadata("drv_err", tokenProvider)
        assertEquals("cloud_error", errRes.status)
    }
}
