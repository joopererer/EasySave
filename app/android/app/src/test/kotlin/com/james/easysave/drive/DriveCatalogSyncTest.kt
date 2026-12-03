package com.james.easysave.drive

import android.content.Context
import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveCatalogSyncTest {

    private class InMemoryPrefs : ReconcilePrefs {
        private val map = HashMap<String, Any>()
        override fun getString(key: String): String? = map[key] as? String
        override fun getLong(key: String, defValue: Long): Long = (map[key] as? Long) ?: defValue
        override fun putString(key: String, value: String?) {
            if (value == null) map.remove(key) else map[key] = value
        }

        override fun putLong(key: String, value: Long) {
            map[key] = value
        }
    }

    private lateinit var context: Context
    private lateinit var server: MockWebServer
    private lateinit var store: DriveUploadStore
    private lateinit var prefs: InMemoryPrefs
    private var clock = 1_700_000_000_000L

    private val tokenProvider = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "tok_1"
        override suspend fun refreshAccessToken(failedToken: String) = "tok_2"
    }

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
        server = MockWebServer()
        server.start()
        store = DriveUploadStore(context, "drive_catalog_sync_${System.nanoTime()}.db")
        prefs = InMemoryPrefs()
        clock = 1_700_000_000_000L
    }

    @After
    fun tearDown() {
        store.close()
        try {
            server.close()
        } catch (_: Throwable) {
        }
    }

    private fun createApi(
        backoffMs: List<Long> = listOf(5L, 10L, 20L),
        recordedDelays: MutableList<Long>? = null,
    ): DriveApiClient = DriveApiClient(
        apiBaseUrl = server.url("/"),
        uploadBaseUrl = server.url("/upload"),
        chunkSizeBytes = 1024L,
        rateLimitBackoffMs = backoffMs,
        delayFn = { ms -> recordedDelays?.add(ms) },
    )

    private fun createSyncer(
        api: DriveApiClient = createApi(),
        maxConcurrency: Int = DriveCatalogSyncer.MAX_JSON_FETCH_CONCURRENCY,
    ): DriveCatalogSyncer = DriveCatalogSyncer(
        api = api,
        tokenProvider = tokenProvider,
        cacheStore = store,
        prefs = prefs,
        nowMs = { clock },
        maxConcurrency = maxConcurrency,
    )

    private fun postListingJson(count: Int, modPrefix: String = "2026-12-01T10:00:"): String {
        val items = (1..count).joinToString(",") { i ->
            val sec = "%02d".format(i % 60)
            """
            {
              "id": "pf_$i",
              "size": "120",
              "md5Checksum": "md5_p_$i",
              "modifiedTime": "${modPrefix}${sec}Z",
              "trashed": false,
              "appProperties": {"kind": "post", "postKey": "xhs:post_$i", "schema": "1"}
            }
            """.trimIndent()
        }
        return """{"files":[$items]}"""
    }

    private fun mediaListingJson(count: Int): String {
        val items = (1..count).joinToString(",") { i ->
            """
            {
              "id": "mf_$i",
              "size": "4096",
              "md5Checksum": "md5_m_$i",
              "modifiedTime": "2026-12-01T10:00:00Z",
              "trashed": false,
              "appProperties": {
                "kind": "media",
                "assetId": "xhs:post_$i#1:main",
                "platform": "xhs",
                "postId": "post_$i",
                "itemIndex": "1",
                "role": "main"
              }
            }
            """.trimIndent()
        }
        return """{"files":[$items]}"""
    }

    private fun postBodyJson(i: Int, title: String = "Title $i"): String =
        """{"schema":1,"platform":"xhs","postId":"post_$i","title":"$title","files":[{"itemIndex":1,"role":"main","assetId":"xhs:post_$i#1:main","driveFileId":"mf_$i","fileName":"post_${i}_1.jpg","mime":"image/jpeg","size":4096,"md5":"md5_m_$i"}]}"""

    @Test
    fun `first sync caches 125 jsons and second sync hits cache`() =
        runBlocking {
            val count = 125
            val jsonDownloadCount = AtomicInteger(0)
            val changesCallCount = AtomicInteger(0)
            val listCallCount = AtomicInteger(0)

            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val path = request.url.encodedPath
                    val query = request.url.queryParameter("q").orEmpty()
                    val alt = request.url.queryParameter("alt").orEmpty()
                    return when {
                        path == "/drive/v3/files" && query.contains("kind' and value='post'") -> {
                            listCallCount.incrementAndGet()
                            MockResponse.Builder().code(200).body(postListingJson(count)).build()
                        }
                        path == "/drive/v3/files" && query.contains("kind' and value='media'") -> {
                            listCallCount.incrementAndGet()
                            MockResponse.Builder().code(200).body(mediaListingJson(count)).build()
                        }
                        path == "/drive/v3/changes/startPageToken" -> {
                            MockResponse.Builder().code(200).body("""{"startPageToken":"tok_1"}""").build()
                        }
                        path.startsWith("/drive/v3/files/pf_") && alt == "media" -> {
                            val idx = path.removePrefix("/drive/v3/files/pf_").toInt()
                            jsonDownloadCount.incrementAndGet()
                            MockResponse.Builder().code(200).body(postBodyJson(idx)).build()
                        }
                        path == "/drive/v3/changes" -> {
                            changesCallCount.incrementAndGet()
                            assertEquals("tok_1", request.url.queryParameter("pageToken"))
                            MockResponse.Builder()
                                .code(200)
                                .body("""{"changes":[],"newStartPageToken":"tok_2"}""")
                                .build()
                        }
                        else -> MockResponse.Builder().code(404).build()
                    }
                }
            }

            val events = CopyOnWriteArrayList<CatalogSyncProgress>()
            val first = createSyncer().sync { events.add(it) }

            assertEquals("full", first.mode)
            assertEquals(count, first.posts.size)
            assertEquals(count, first.media.size)
            assertEquals(count, first.fetched)
            assertEquals(0, first.cached)
            assertEquals(count, jsonDownloadCount.get())
            assertEquals(2, listCallCount.get())
            assertEquals("tok_1", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
            assertTrue(events.any { it.stage == "listing" })
            assertTrue(events.any { it.stage == "fetching_json" && it.completed == count && it.total == count })
            assertEquals(count, store.getAllPostCaches().size)
            assertEquals(count, store.getAllRemoteMediaCaches().size)

            // 2nd sync: only calls changes.list, zero JSON downloads, zero baseline lists.
            val prevDownloads = jsonDownloadCount.get()
            val prevLists = listCallCount.get()
            clock += 5_000L
            val second = createSyncer().sync()

            assertEquals("cached", second.mode)
            assertEquals(count, second.posts.size)
            assertEquals(count, second.media.size)
            assertEquals(0, second.fetched)
            assertEquals(count, second.cached)
            assertEquals(prevDownloads, jsonDownloadCount.get())
            assertEquals(prevLists, listCallCount.get())
            assertEquals(1, changesCallCount.get())
            assertEquals("tok_2", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
        }

    @Test
    fun `incremental sync fetches 1 changed json and deletes trashed`() =
        runBlocking {
            // Seed 3 cached posts + 3 cached media files.
            for (i in 1..3) {
                store.upsertPostCache(
                    DriveCachedPost(
                        driveFileId = "pf_$i",
                        postKey = "xhs:post_$i",
                        modifiedTime = "2026-12-01T10:00:0${i}Z",
                        md5Checksum = "old_md5_$i",
                        jsonContent = postBodyJson(i, "Old $i"),
                        fetchedAt = clock - 10_000L,
                    ),
                )
                store.upsertRemoteMediaCache(
                    DriveCachedRemoteMedia(
                        driveFileId = "mf_$i",
                        assetId = "xhs:post_$i#1:main",
                        size = 1000L,
                        md5 = "mmd5_$i",
                        modifiedTime = "2026-12-01T10:00:00Z",
                        trashed = false,
                        platform = "xhs",
                        postId = "post_$i",
                        itemIndex = 1,
                        role = "main",
                    ),
                )
            }
            prefs.putLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 1L)
            prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_10")

            val downloadedIds = CopyOnWriteArrayList<String>()
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val path = request.url.encodedPath
                    return when {
                        path == "/drive/v3/changes" -> {
                            MockResponse.Builder()
                                .code(200)
                                .body(
                                    """
                                    {
                                      "newStartPageToken": "tok_11",
                                      "changes": [
                                        {
                                          "fileId": "pf_2",
                                          "file": {
                                            "id": "pf_2",
                                            "size": "130",
                                            "md5Checksum": "new_md5_2",
                                            "modifiedTime": "2026-12-02T12:00:00Z",
                                            "trashed": false,
                                            "appProperties": {"kind": "post", "postKey": "xhs:post_2", "schema": "1"}
                                          }
                                        },
                                        {
                                          "fileId": "pf_1",
                                          "file": {
                                            "id": "pf_1",
                                            "size": "120",
                                            "md5Checksum": "old_md5_1",
                                            "modifiedTime": "2026-12-01T10:00:01Z",
                                            "trashed": false,
                                            "appProperties": {"kind": "post", "postKey": "xhs:post_1", "schema": "1"}
                                          }
                                        },
                                        {
                                          "fileId": "pf_3",
                                          "file": {
                                            "id": "pf_3",
                                            "trashed": true,
                                            "appProperties": {"kind": "post", "postKey": "xhs:post_3"}
                                          }
                                        },
                                        {
                                          "fileId": "mf_3",
                                          "removed": true
                                        }
                                      ]
                                    }
                                    """.trimIndent(),
                                )
                                .build()
                        }
                        path == "/drive/v3/files/pf_2" && request.url.queryParameter("alt") == "media" -> {
                            downloadedIds.add("pf_2")
                            MockResponse.Builder().code(200).body(postBodyJson(2, "Updated 2")).build()
                        }
                        else -> MockResponse.Builder().code(404).build()
                    }
                }
            }

            val res = createSyncer().sync()

            assertEquals("incremental", res.mode)
            assertEquals(listOf("pf_2"), downloadedIds.toList())
            assertEquals(1, res.fetched)
            assertEquals(1, res.cached) // pf_1 kept, pf_3 trashed/deleted -> 2 active posts
            assertEquals(2, res.posts.size)
            assertTrue(store.getPostCache("pf_2")?.jsonContent?.contains("Updated 2") == true)
            assertNull(store.getPostCache("pf_3"))
            assertNull(store.getRemoteMediaCache("mf_3"))
            assertEquals(2, res.media.size)
            assertEquals("tok_11", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
        }

    @Test
    fun `410 expired token rebuilds full baseline reusing cached jsons`() =
        runBlocking {
            // Seed pf_1 (unchanged) and pf_2 (will report a newer modifiedTime on full listing).
            store.upsertPostCache(
                DriveCachedPost(
                    driveFileId = "pf_1",
                    postKey = "xhs:post_1",
                    modifiedTime = "2026-12-01T10:00:00Z",
                    md5Checksum = "md5_1",
                    jsonContent = postBodyJson(1, "Cached 1"),
                    fetchedAt = clock - 5_000L,
                ),
            )
            store.upsertPostCache(
                DriveCachedPost(
                    driveFileId = "pf_2",
                    postKey = "xhs:post_2",
                    modifiedTime = "2026-12-01T10:00:00Z",
                    md5Checksum = "md5_2_old",
                    jsonContent = postBodyJson(2, "Stale 2"),
                    fetchedAt = clock - 5_000L,
                ),
            )
            prefs.putLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 1L)
            prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_expired")

            val downloadedIds = CopyOnWriteArrayList<String>()
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val path = request.url.encodedPath
                    val query = request.url.queryParameter("q").orEmpty()
                    return when {
                        path == "/drive/v3/changes" -> {
                            MockResponse.Builder().code(410).body("""{"error":{"code":410}}""").build()
                        }
                        path == "/drive/v3/files" && query.contains("kind' and value='post'") -> {
                            MockResponse.Builder()
                                .code(200)
                                .body(
                                    """
                                    {
                                      "files": [
                                        {
                                          "id": "pf_1",
                                          "size": "120",
                                          "md5Checksum": "md5_1",
                                          "modifiedTime": "2026-12-01T10:00:00Z",
                                          "trashed": false,
                                          "appProperties": {"kind": "post", "postKey": "xhs:post_1"}
                                        },
                                        {
                                          "id": "pf_2",
                                          "size": "125",
                                          "md5Checksum": "md5_2_new",
                                          "modifiedTime": "2026-12-02T10:00:00Z",
                                          "trashed": false,
                                          "appProperties": {"kind": "post", "postKey": "xhs:post_2"}
                                        }
                                      ]
                                    }
                                    """.trimIndent(),
                                )
                                .build()
                        }
                        path == "/drive/v3/files" && query.contains("kind' and value='media'") -> {
                            MockResponse.Builder().code(200).body(mediaListingJson(2)).build()
                        }
                        path == "/drive/v3/changes/startPageToken" -> {
                            MockResponse.Builder().code(200).body("""{"startPageToken":"tok_fresh"}""").build()
                        }
                        path == "/drive/v3/files/pf_2" && request.url.queryParameter("alt") == "media" -> {
                            downloadedIds.add("pf_2")
                            MockResponse.Builder().code(200).body(postBodyJson(2, "Fresh 2")).build()
                        }
                        else -> MockResponse.Builder().code(404).build()
                    }
                }
            }

            val res = createSyncer().sync()

            assertEquals("full", res.mode)
            assertEquals(listOf("pf_2"), downloadedIds.toList())
            assertEquals(1, res.fetched)
            assertEquals(1, res.cached)
            assertEquals(2, res.posts.size)
            assertEquals("tok_fresh", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
        }

    @Test
    fun `concurrency caps at 8 and 429 or 403 backs off`() =
        runBlocking {
            val count = 24
            val inFlight = AtomicInteger(0)
            val maxObserved = AtomicInteger(0)
            val attempts = ConcurrentHashMapCompat()

            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val path = request.url.encodedPath
                    val query = request.url.queryParameter("q").orEmpty()
                    return when {
                        path == "/drive/v3/files" && query.contains("kind' and value='post'") ->
                            MockResponse.Builder().code(200).body(postListingJson(count)).build()
                        path == "/drive/v3/files" && query.contains("kind' and value='media'") ->
                            MockResponse.Builder().code(200).body(mediaListingJson(count)).build()
                        path == "/drive/v3/changes/startPageToken" ->
                            MockResponse.Builder().code(200).body("""{"startPageToken":"tok_r"}""").build()
                        path.startsWith("/drive/v3/files/pf_") -> {
                            val current = inFlight.incrementAndGet()
                            maxObserved.updateAndGet { prev -> maxOf(prev, current) }
                            try {
                                Thread.sleep(20)
                                val attempt = attempts.increment(path)
                                if (path == "/drive/v3/files/pf_1" && attempt == 1) {
                                    return MockResponse.Builder()
                                        .code(429)
                                        .addHeader("Retry-After", "2")
                                        .body("""{"error":{"code":429}}""")
                                        .build()
                                }
                                if (path == "/drive/v3/files/pf_2" && attempt == 1) {
                                    return MockResponse.Builder()
                                        .code(403)
                                        .body("""{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}""")
                                        .build()
                                }
                                val idx = path.removePrefix("/drive/v3/files/pf_").toInt()
                                MockResponse.Builder().code(200).body(postBodyJson(idx)).build()
                            } finally {
                                inFlight.decrementAndGet()
                            }
                        }
                        else -> MockResponse.Builder().code(404).build()
                    }
                }
            }

            val delays = CopyOnWriteArrayList<Long>()
            val api = createApi(backoffMs = listOf(10L, 20L, 40L), recordedDelays = delays)
            val res = createSyncer(api = api).sync()

            assertEquals("full", res.mode)
            assertEquals(count, res.posts.size)
            assertTrue("Expected concurrent downloads (>1), observed=${maxObserved.get()}", maxObserved.get() >= 2)
            assertTrue("Expected concurrency <= 8, observed=${maxObserved.get()}", maxObserved.get() <= 8)
            assertTrue("Expected backoff including Retry-After (>=2000ms), got=$delays", delays.any { it >= 2000L })
            assertTrue("Expected backoff from rateLimitExceeded 403, got=$delays", delays.size >= 2)
        }

    @Test
    fun `reconciler change invalidates cache before next sync`() =
        runBlocking {
            store.upsertPostCache(
                DriveCachedPost(
                    driveFileId = "pf_1",
                    postKey = "xhs:post_1",
                    modifiedTime = "2026-12-01T10:00:00Z",
                    md5Checksum = "old_1",
                    jsonContent = postBodyJson(1, "Old 1"),
                    fetchedAt = clock - 10_000L,
                ),
            )
            prefs.putLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 1L)
            prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
            prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")

            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val path = request.url.encodedPath
                    val tok = request.url.queryParameter("pageToken")
                    return when {
                        path == "/drive/v3/changes" && tok == "tok_0" -> {
                            MockResponse.Builder()
                                .code(200)
                                .body(
                                    """
                                    {
                                      "newStartPageToken": "tok_1",
                                      "changes": [
                                        {
                                          "fileId": "pf_1",
                                          "file": {
                                            "id": "pf_1",
                                            "size": "130",
                                            "md5Checksum": "new_1",
                                            "modifiedTime": "2026-12-02T10:00:00Z",
                                            "trashed": false,
                                            "appProperties": {"kind": "post", "postKey": "xhs:post_1", "schema": "1"}
                                          }
                                        }
                                      ]
                                    }
                                    """.trimIndent(),
                                )
                                .build()
                        }
                        path == "/drive/v3/changes" && tok == "tok_1" -> {
                            MockResponse.Builder()
                                .code(200)
                                .body("""{"changes":[],"newStartPageToken":"tok_2"}""")
                                .build()
                        }
                        path == "/drive/v3/files/pf_1" && request.url.queryParameter("alt") == "media" -> {
                            MockResponse.Builder().code(200).body(postBodyJson(1, "From Reconcile 1")).build()
                        }
                        else -> MockResponse.Builder().code(404).build()
                    }
                }
            }

            val reconciler = DriveChangesReconciler(
                api = createApi(),
                tokenProvider = tokenProvider,
                jobStore = store,
                scheduler = object : ReconcileJobSink {
                    override fun markJobState(
                        assetId: String,
                        state: DriveJobState,
                        reason: String?,
                        driveFileId: String?,
                        sessionUri: String?,
                    ): DriveUploadJob? = null

                    override fun kick() {}
                },
                mediaResolver = { null },
                prefs = prefs,
                autoBackup = { false },
                nowMs = { clock },
                catalogCache = store,
            )

            reconciler.reconcile(force = true)
            assertEquals("tok_1", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
            assertEquals(0L, store.getPostCache("pf_1")?.fetchedAt)

            val syncRes = createSyncer().sync()
            assertEquals("incremental", syncRes.mode)
            assertEquals(1, syncRes.fetched)
            assertTrue(syncRes.posts.single().jsonContent.contains("From Reconcile 1"))
            assertFalse(store.getPostCache("pf_1")?.fetchedAt == 0L)
        }

    private class ConcurrentHashMapCompat {
        private val map = java.util.concurrent.ConcurrentHashMap<String, AtomicInteger>()
        fun increment(key: String): Int =
            map.computeIfAbsent(key) { AtomicInteger(0) }.incrementAndGet()
    }
}
