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
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * The restore page and the check of the backups both read what changed on
 * Drive. Neither may hide a change from the other (build 222).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveMarkers222Test {
    private val asset = "xhs:p1#1:main"

    /** A Drive with one media file and one description, and a log of its changes. */
    private inner class FakeDrive : Dispatcher() {
        @Volatile var trashed = false
        @Volatile var expired = ""
        @Volatile var revision = 1
        @Volatile var failListing = false
        @Volatile var duringListing: (() -> Unit)? = null
        val log = java.util.concurrent.CopyOnWriteArrayList<String>()
        val requests = java.util.concurrent.CopyOnWriteArrayList<String>()

        fun trash(value: Boolean) {
            trashed = value
            log.add("drv1")
        }

        fun describe() {
            revision++
            log.add("json1")
        }

        private fun media() = """{"id":"drv1","appProperties":{"assetId":"$asset","kind":"media","platform":"xhs",""" +
            """"postId":"p1","itemIndex":"1","role":"main"},"size":"100","md5Checksum":"m1","trashed":$trashed}"""

        private fun description() = """{"id":"json1","appProperties":{"kind":"post","postKey":"xhs:p1"},"size":"9",""" +
            """"md5Checksum":"j$revision","modifiedTime":"2026-12-01T10:00:0${revision}Z","trashed":false}"""

        fun count(part: String) = requests.count { part in it }

        override fun dispatch(request: RecordedRequest): MockResponse {
            val path = request.url.encodedPath
            val query = request.url.queryParameter("q").orEmpty()
            requests.add("$path $query")
            return when {
                path.endsWith("/startPageToken") -> MockResponse(body = """{"startPageToken":"${log.size}"}""")
                path.endsWith("/changes") -> {
                    val from = request.url.queryParameter("pageToken")!!
                    if (from == expired) return MockResponse(code = 410, body = "{}")
                    // Like Drive: which files changed since then, each with its state of now.
                    val changed = log.drop(from.toInt()).distinct().joinToString(",") {
                        """{"fileId":"$it","removed":false,"file":${if (it == "drv1") media() else description()}}"""
                    }
                    MockResponse(body = """{"changes":[$changed],"newStartPageToken":"${log.size}"}""")
                }
                path.endsWith("/json1") -> MockResponse(body = """{"schema":2,"revision":$revision}""")
                failListing -> MockResponse(code = 403)
                "post" in query -> MockResponse(body = """{"files":[${description()}]}""")
                "media" in query -> {
                    val body = """{"files":[${if (trashed) "" else media()}]}"""
                    duringListing?.invoke()
                    duringListing = null
                    MockResponse(body = body)
                }
                else -> MockResponse(code = 404)
            }
        }
    }

    private val drive = FakeDrive()
    private val server = MockWebServer()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private val prefs = object : ReconcilePrefs {
        val map = HashMap<String, Any?>()
        override fun getString(key: String) = map[key] as? String
        override fun getLong(key: String, defValue: Long) = map[key] as? Long ?: defValue
        override fun putString(key: String, value: String?) { map[key] = value }
        override fun putLong(key: String, value: Long) { map[key] = value }
    }
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler

    @Before
    fun setUp() {
        server.dispatcher = drive
        server.start()
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "markers222_${System.nanoTime()}.db")
        store.upsertJob(
            DriveUploadJob(
                asset, "101", "xhs", "p1", 1, "main", "a.jpg", "image/jpeg", 1L, 100,
                state = DriveJobState.DONE, driveFileId = "drv1", md5 = "m1",
            ),
        )
        scheduler = DriveUploadScheduler(
            jobStore = store, folderCache = store, apiClient = api(), tokenProvider = tokens, mediaResolver = { null },
            networkChecker = object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = true
            },
            scope = scope,
        ).also { it.pauseQueue("user") }
    }

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        store.close()
        server.close()
    }

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    /** "Check now" on the backup page. */
    private fun check() = runBlocking {
        DriveChangesReconciler(
            api(), tokens, store, scheduler, { null }, prefs, { false }, catalogCache = store,
        ).reconcile(force = true)
    }

    /** What opening the restore page does. */
    private fun openRestorePage() = runBlocking { DriveCatalogSyncer(api(), tokens, store, prefs).sync() }

    private fun state() = store.getJob(asset)?.state
    private fun marker() = prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN)

    @Test
    fun `a file trashed before the restore page was opened is still found missing`() {
        assertEquals("baseline", check().mode)
        openRestorePage()
        drive.trash(true)
        assertEquals(0, openRestorePage().media.size)
        assertEquals("changes", check().mode)
        assertEquals(DriveJobState.CLOUD_MISSING, state())
    }

    @Test
    fun `a file restored before the restore page was opened is backed up again`() {
        check()
        openRestorePage()
        drive.trash(true)
        check()
        assertEquals(DriveJobState.CLOUD_MISSING, state())
        drive.trash(false)
        assertEquals(1, openRestorePage().media.size)
        check()
        assertEquals(DriveJobState.DONE, state())
    }

    @Test
    fun `the first check is a full one although the restore page came first`() {
        assertEquals("full", openRestorePage().mode)
        assertNull(marker())
        assertEquals("baseline", check().mode)
    }

    @Test
    fun `the restore page is right after a check and downloads nothing twice`() {
        openRestorePage()
        check()
        drive.trash(true)
        check()
        val page = openRestorePage()
        assertEquals(0, page.media.size)
        assertEquals(1, page.posts.size)
        assertEquals(1, drive.count("/json1"))
    }

    @Test
    fun `after the update the restore page goes on from the marker of the check`() {
        // What an older version left: a catalog and one marker for both.
        openRestorePage()
        prefs.map.keys.filter { "token" in it }.forEach(prefs.map::remove)
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "0")
        val listings = drive.count("kind")
        drive.trash(true)
        val page = openRestorePage()
        assertEquals("incremental", page.mode)
        assertEquals(0, page.media.size)
        assertEquals(listings, drive.count("kind"))
        assertEquals(1, drive.count("/json1"))
        assertEquals("0", marker())
    }

    @Test
    fun `the full check after the update does not hide a description from the restore page`() {
        openRestorePage()
        prefs.map.keys.filter { "token" in it }.forEach(prefs.map::remove)
        prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "0")
        prefs.putLong(DriveChangesReconciler.PREF_LAST_MS, 1L)
        prefs.putLong(DriveChangesReconciler.PREF_EPOCH, 4L)
        drive.describe()
        assertEquals("baseline", check().mode)
        assertEquals("1", marker())
        val page = openRestorePage()
        assertEquals("incremental", page.mode)
        assertEquals("""{"schema":2,"revision":2}""", page.posts.single().jsonContent)
    }

    @Test
    fun `an expired marker of the restore page leaves the check alone`() {
        check()
        openRestorePage()
        drive.trash(true)
        openRestorePage()
        // The marker of the page is now 1, the one of the check still 0.
        drive.expired = "1"
        assertEquals("full", openRestorePage().mode)
        assertEquals("0", marker())
        check()
        assertEquals(DriveJobState.CLOUD_MISSING, state())
    }

    @Test
    fun `a failed reading after an expired marker starts over the next time`() {
        check()
        openRestorePage()
        drive.trash(true)
        check()
        prefs.map.keys.filter { "catalog_page" in it }.forEach { prefs.map[it] = "7" }
        drive.expired = "7"
        drive.failListing = true
        assertTrue(runCatching { openRestorePage() }.isFailure)
        // Not from the marker of the check, which may be ahead of the catalog.
        drive.failListing = false
        assertEquals("full", openRestorePage().mode)
    }

    @Test
    fun `a change while the full check lists the files is found by the next check`() {
        drive.duringListing = { drive.trash(true) }
        assertEquals("baseline", check().mode)
        assertEquals(DriveJobState.DONE, state())
        assertEquals("changes", check().mode)
        assertEquals(DriveJobState.CLOUD_MISSING, state())
    }

    @Test
    fun `a change while the restore page lists the files is found when it is opened again`() {
        drive.duringListing = { drive.trash(true) }
        assertEquals(1, openRestorePage().media.size)
        assertEquals(0, openRestorePage().media.size)
    }
}
