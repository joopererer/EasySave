package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger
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
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog

/** A post's description file is written only when its content changed (build 221). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DrivePostUnchanged221Test {
    private val post = "post:xhs:p1"
    private val server = MockWebServer()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler

    /** The description file on Drive. */
    @Volatile private var remote: ByteArray? = null
    @Volatile private var hasMd5 = true
    @Volatile private var changes = ""
    private val writes = AtomicInteger()
    private val lookups = AtomicInteger()
    private val reasons = java.util.Collections.synchronizedList(mutableListOf<String>())

    private fun md5(bytes: ByteArray) =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                return when {
                    path.startsWith("/session") -> {
                        val bytes = request.body!!.toByteArray()
                        remote = bytes
                        writes.incrementAndGet()
                        MockResponse(body = """{"id":"json1","md5Checksum":"${md5(bytes)}","size":"${bytes.size}"}""")
                    }
                    path.startsWith("/upload") -> MockResponse.Builder().code(200)
                        .addHeader("Location", server.url("/session/1").toString()).build()
                    path.endsWith("/changes") ->
                        MockResponse(body = """{"changes":[$changes],"newStartPageToken":"next"}""")
                    "postKey" in request.url.queryParameter("q").orEmpty() -> {
                        lookups.incrementAndGet()
                        val file = remote?.let {
                            val sum = if (hasMd5) ""","md5Checksum":"${md5(it)}"""" else ""
                            """{"id":"json1","size":"${it.size}"$sum}"""
                        }
                        MockResponse(body = """{"files":[${file.orEmpty()}]}""")
                    }
                    path.endsWith("/files") && request.method == "GET" -> MockResponse(body = """{"files":[]}""")
                    else -> MockResponse(body = """{"id":"folder","trashed":false}""")
                }
            }
        }
        server.start()
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "post221_${System.nanoTime()}.db")
        val builder = NativePostJsonBuilder(store, store)
        scheduler = DriveUploadScheduler(
            jobStore = store, folderCache = store, apiClient = api(), tokenProvider = tokens,
            mediaResolver = { null }, postJsonBuilder = { platform, id -> builder.build(platform, id) },
            networkChecker = object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = true
            },
            scope = scope,
        )
        for (i in 1..2) store.upsertJob(media(i))
        assertEquals(2, scheduler.snapshot().size)
    }

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        store.close()
        server.close()
    }

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    private fun media(index: Int) = DriveUploadJob(
        "xhs:p1#$index:main", "$index", "xhs", "p1", index, "main", "$index.jpg", "image/jpeg", 1L, 100,
        state = DriveJobState.DONE, driveFileId = "drv$index", md5 = "m$index",
    )

    /** Runs the task of the post to its end. */
    private fun describe(reason: String = "backfill") {
        val before = lookups.get()
        assertTrue(scheduler.enqueuePostJson("xhs", "p1", reason))
        awaitDescription(before)
    }

    private fun awaitDescription(lookupsBefore: Int) {
        val end = System.currentTimeMillis() + 10_000
        while (lookups.get() == lookupsBefore || store.getJob(post)?.state != DriveJobState.DONE) {
            if (System.currentTimeMillis() > end) error("not described: ${store.getJob(post)}")
            Thread.sleep(10)
        }
        runBlocking { scheduler.awaitActorIdle() }
    }

    private fun described() = JSONObject(String(remote!!)).getJSONArray("files").let { files ->
        (0 until files.length()).map { files.getJSONObject(it).getInt("itemIndex") }
    }

    private fun change(trashed: Boolean) {
        changes = """{"fileId":"drv2","removed":false,"file":{"id":"drv2","size":"100","md5Checksum":"m2",""" +
            """"trashed":$trashed,"appProperties":{"assetId":"xhs:p1#2:main","kind":"media"}}}"""
        val prefs = object : ReconcilePrefs {
            val map = hashMapOf<String, Any?>(
                DriveChangesReconciler.PREF_START_PAGE_TOKEN to "old",
                DriveChangesReconciler.PREF_EPOCH to DriveChangesReconciler.RECONCILE_EPOCH,
                DriveChangesReconciler.PREF_LAST_MS to 1L,
            )
            override fun getString(key: String) = map[key] as? String
            override fun getLong(key: String, defValue: Long) = map[key] as? Long ?: defValue
            override fun putString(key: String, value: String?) { map[key] = value }
            override fun putLong(key: String, value: Long) { map[key] = value }
        }
        val before = lookups.get()
        val result = runBlocking {
            DriveChangesReconciler(
                api(), tokens, store, scheduler, { null }, prefs, { false },
                postJsonEnqueue = { posts, reason ->
                    reasons += reason
                    posts.count { (platform, id) -> scheduler.enqueuePostJson(platform, id, reason) }
                },
            ).reconcile(force = true)
        }
        assertEquals("changes", result.mode)
        awaitDescription(before)
    }

    @Test
    fun `the same content is not written again`() {
        describe()
        assertEquals(1, writes.get())
        val first = store.getJob(post)!!
        ShadowLog.clear()

        describe()

        assertEquals(1, writes.get())
        val again = store.getJob(post)!!
        assertEquals(DriveJobState.DONE, again.state)
        assertEquals("json1", again.driveFileId)
        assertEquals(first.md5, again.md5)
        assertEquals(1, ShadowLog.getLogs().count { it.type != android.util.Log.DEBUG && "post_unchanged" in it.msg.orEmpty() })
    }

    @Test
    fun `other content is written`() {
        describe()
        store.upsertPostMeta(DrivePostMeta("xhs:p1", "xhs", "p1", title = "new title", downloadedAt = 1L))
        describe()
        assertEquals(2, writes.get())
        assertEquals("new title", JSONObject(String(remote!!)).getString("title"))
    }

    @Test
    fun `a file on Drive that was changed or has no MD5 is written`() {
        describe()
        remote = "{}".toByteArray()
        describe()
        assertEquals(listOf(1, 2), described())
        assertEquals(2, writes.get())
        hasMd5 = false
        describe()
        assertEquals(3, writes.get())
    }

    @Test
    fun `a post that loses one of its files is described again, and once more when it is back`() {
        describe()
        assertEquals(listOf(1, 2), described())

        change(trashed = true)
        assertEquals(DriveJobState.CLOUD_MISSING, store.getJob("xhs:p1#2:main")?.state)
        assertEquals(listOf(1), described())
        assertEquals(2, writes.get())

        change(trashed = false)
        assertEquals(DriveJobState.DONE, store.getJob("xhs:p1#2:main")?.state)
        assertEquals(listOf(1, 2), described())
        assertEquals(3, writes.get())
        assertEquals(listOf("cloud_state_changed", "cloud_state_changed"), reasons)
    }
}
