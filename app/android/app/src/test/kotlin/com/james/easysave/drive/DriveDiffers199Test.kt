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
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.security.MessageDigest

/** Reconciliation against the real store and scheduler, plus the read-only version check. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveDiffers199Test {
    private val asset = "xhs:p1#1:main"
    private val server = MockWebServer()
    private val methods = java.util.Collections.synchronizedList(mutableListOf<String>())
    private var files = ""
    private var changes = ""
    private var revisions: (String) -> MockResponse = { MockResponse(code = 404) }
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler
    private var local: ByteArray? = null
    private val prefs = object : ReconcilePrefs {
        val map = HashMap<String, Any?>()
        override fun getString(key: String) = map[key] as? String
        override fun getLong(key: String, defValue: Long) = map[key] as? Long ?: defValue
        override fun putString(key: String, value: String?) { map[key] = value }
        override fun putLong(key: String, value: Long) { map[key] = value }
    }

    private fun md5(bytes: ByteArray) =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    private fun resolve(bytes: ByteArray) = ResolvedDriveSource(
        object : DriveUploadSource {
            override val totalSize = bytes.size.toLong()
            override fun openInputStream(offset: Long) =
                ByteArrayInputStream(bytes, offset.toInt(), bytes.size - offset.toInt())
        },
        bytes.size.toLong(), "image/jpeg", "a.jpg",
    )

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                methods.add(request.method)
                val path = request.url.encodedPath
                val body = when {
                    path.endsWith("/revisions") -> return revisions(path.split('/').let { it[it.size - 2] })
                    path.endsWith("/startPageToken") -> """{"startPageToken":"next"}"""
                    path.endsWith("/changes") -> """{"changes":[$changes],"newStartPageToken":"next"}"""
                    else -> """{"files":[$files]}"""
                }
                return MockResponse(body = body)
            }
        }
        server.start()
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "differs199.db")
        scheduler = DriveUploadScheduler(
            jobStore = store, folderCache = store, apiClient = api(), tokenProvider = tokens,
            mediaResolver = { local?.let(::resolve) }, networkChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
        }, scope = scope,
        )
    }

    @After
    fun tearDown() {
        // Nothing here may write to Drive.
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        assertTrue(methods.all { it == "GET" })
        store.close()
        server.close()
    }

    private fun backedUp(size: Long, md5: String?) = store.upsertJob(
        DriveUploadJob(
            asset, "101", "xhs", "p1", 1, "main", "a.jpg", "image/jpeg", 1L, size,
            state = DriveJobState.DONE, driveFileId = "drv1", md5 = md5, queueHidden = true,
        ),
    )

    private fun remote(size: Int, md5: String, id: String = "drv1") =
        """{"id":"$id","appProperties":{"assetId":"$asset","kind":"media"},"size":"$size","md5Checksum":"$md5","trashed":false}"""

    private fun reconcile(facts: LocalMediaFacts? = null) = runBlocking {
        DriveChangesReconciler(
            api(), tokens, store, scheduler, { local?.let(::resolve) }, prefs, { true },
            localFacts = { _, _, _, _ -> LocalMediaLookup(facts, true) },
        ).reconcile(force = true)
    }

    private fun expectDiffers(result: ReconcileResult, reason: String) {
        assertEquals(listOf(1, 0, 0), listOf(result.differing, result.missing, result.requeued))
        val job = store.getJob(asset)!!
        assertEquals(DriveJobState.SKIPPED, job.state)
        assertEquals(reason, job.reason)
        assertFalse("shown in the queue", job.queueHidden)
        assertNull(job.uploadSuccessAt)
    }

    @Test
    fun `same size with another MD5 is not backed up`() {
        local = ByteArray(100) { 1 }
        backedUp(100, md5(local!!))
        files = remote(100, md5(ByteArray(100) { 2 }))
        expectDiffers(reconcile(), "local_md5")
        // Stays so, and the post JSON still lists the file as it is on Drive.
        assertEquals(0, reconcile().differing)
        val listed = JSONObject(NativePostJsonBuilder(store, store, { emptyList() }).build("xhs", "p1")!!)
            .getJSONArray("files").getJSONObject(0)
        assertEquals("drv1", listed.getString("driveFileId"))
        assertEquals(md5(ByteArray(100) { 2 }), listed.getString("md5"))
    }

    @Test
    fun `a change of the size on Drive is reported with its kind`() {
        local = ByteArray(100) { 1 }
        backedUp(100, md5(local!!))
        prefs.map[DriveChangesReconciler.PREF_START_PAGE_TOKEN] = "old"
        prefs.map[DriveChangesReconciler.PREF_EPOCH] = DriveChangesReconciler.RECONCILE_EPOCH
        changes = """{"removed":false,"file":${remote(60, "0".repeat(32))}}"""
        val result = reconcile()
        assertEquals("changes", result.mode)
        expectDiffers(result, "local_larger")
    }

    @Test
    fun `an outdated record is checked against the file on the phone`() {
        local = ByteArray(100) { 1 }
        backedUp(70, null)
        files = remote(100, md5(local!!))
        assertEquals(0, reconcile().differing)
        assertEquals(DriveJobState.DONE, store.getJob(asset)!!.state)
    }

    @Test
    fun `one identical copy is enough`() {
        local = ByteArray(100) { 1 }
        backedUp(100, md5(local!!))
        files = remote(100, md5(local!!)) + "," + remote(300, "0".repeat(32), id = "drv2")
        assertEquals(0, reconcile().differing)
    }

    @Test
    fun `a lost record is not restored as backed up when the phone has another file`() {
        local = ByteArray(40)
        files = remote(100, "0".repeat(32))
        val result = reconcile(LocalMediaFacts(mediaId = "101", fileName = "a.jpg", mimeType = "image/jpeg", downloadedAt = 1L, size = 100L, md5 = null))
        assertEquals(1, result.adopted)
        expectDiffers(result, "local_smaller")
    }

    @Test
    fun `versions are counted without touching a file`() = runBlocking {
        files = listOf("a", "b", "c", "d").joinToString(",") { remote(1, "0".repeat(32), id = it) }
        revisions = { id ->
            when (id) {
                "a" -> MockResponse(body = """{"revisions":[{"modifiedTime":"2026-12-01T00:00:00.000Z"},{"modifiedTime":"2026-12-20T00:00:00.000Z"}]}""")
                "b" -> MockResponse(body = """{"revisions":[{"modifiedTime":"2026-12-11T00:00:00Z"},{"modifiedTime":"2026-12-12T00:00:00Z"}]}""")
                "c" -> MockResponse(body = """{"revisions":[{"modifiedTime":"2026-01-01T00:00:00Z"}]}""")
                else -> MockResponse(code = 404)
            }
        }
        val now = java.time.Instant.parse("2026-12-23T12:00:00Z").toEpochMilli()
        assertEquals(
            DriveRevisionScan.Result(files = 4, multiple = 2, oldestDays = 22, failed = 1),
            DriveRevisionScan(api(), tokens) { now }.run(),
        )
    }
}
