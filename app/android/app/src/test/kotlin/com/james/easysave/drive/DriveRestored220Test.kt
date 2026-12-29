package com.james.easysave.drive

import android.database.sqlite.SQLiteDatabase
import android.util.Log
import com.james.easysave.transfer.DriveRestoreSource
import com.james.easysave.transfer.NetworkCapabilityChecker
import com.james.easysave.transfer.TransferChannels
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
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog
import java.io.ByteArrayInputStream
import java.security.MessageDigest

/** Files that come back from the Drive trash, and missing backups of deleted posts (build 220). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveRestored220Test {
    private val asset = "xhs:p1#1:main"
    private val bytes = ByteArray(100) { 1 }
    private val other = ByteArray(100) { 2 }
    private val server = MockWebServer()
    private val methods = java.util.Collections.synchronizedList(mutableListOf<String>())
    private var files = ""
    private var changes = ""
    private var failListing = false
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val local = HashMap<String, ByteArray>()
    private val deletedPosts = HashSet<String>()
    private var auto = true
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler
    private val prefs = object : ReconcilePrefs {
        val map = HashMap<String, Any?>()
        override fun getString(key: String) = map[key] as? String
        override fun getLong(key: String, defValue: Long) = map[key] as? Long ?: defValue
        override fun putString(key: String, value: String?) { map[key] = value }
        override fun putLong(key: String, value: Long) { map[key] = value }
    }

    private fun md5(value: ByteArray) =
        MessageDigest.getInstance("MD5").digest(value).joinToString("") { "%02x".format(it) }

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    private fun resolve(mediaId: String): ResolvedDriveSource? = local[mediaId]?.let { value ->
        ResolvedDriveSource(
            object : DriveUploadSource {
                override val totalSize = value.size.toLong()
                override fun openInputStream(offset: Long) =
                    ByteArrayInputStream(value, offset.toInt(), value.size - offset.toInt())
            },
            value.size.toLong(), "image/jpeg", "a.jpg",
        )
    }

    private fun newScheduler() = DriveUploadScheduler(
        jobStore = store, folderCache = store, apiClient = api(), tokenProvider = tokens,
        mediaResolver = ::resolve, networkChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
        }, scope = scope,
    )

    @Before
    fun setUp() {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                methods.add(request.method)
                val path = request.url.encodedPath
                return when {
                    path.endsWith("/startPageToken") -> MockResponse(body = """{"startPageToken":"next"}""")
                    path.endsWith("/changes") ->
                        MockResponse(body = """{"changes":[$changes],"newStartPageToken":"next"}""")
                    failListing -> MockResponse(code = 403)
                    else -> MockResponse(body = """{"files":[$files]}""")
                }
            }
        }
        server.start()
        store = DriveUploadStore(RuntimeEnvironment.getApplication(), "restored220_${System.nanoTime()}.db")
        scheduler = newScheduler()
        // A queued file stays queued, so that a wrong upload is visible in the store.
        scheduler.pauseQueue("user")
    }

    @After
    fun tearDown() {
        // Nothing here may write to Drive.
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        assertTrue(methods.all { it == "GET" })
        store.close()
        server.close()
    }

    private fun seed(
        id: String = asset,
        md5: String? = md5(bytes),
        state: DriveJobState = DriveJobState.CLOUD_MISSING,
        reason: String? = "cloud_missing",
        hidden: Boolean = false,
    ) = store.upsertJob(
        DriveUploadJob(
            id, "101", "xhs", id.substringAfter(':').substringBefore('#'), 1, "main", "a.jpg", "image/jpeg", 1L, 100,
            state = state, reason = reason, md5 = md5, queueHidden = hidden,
            driveFileId = "drv1".takeIf { state != DriveJobState.CLOUD_MISSING },
        ),
    )

    private fun remote(value: ByteArray, id: String = asset, trashed: Boolean = false) =
        """{"id":"drv1","appProperties":{"assetId":"$id","kind":"media"},"size":"${value.size}",""" +
            """"md5Checksum":"${md5(value)}","trashed":$trashed}"""

    private fun reconcile() = runBlocking {
        DriveChangesReconciler(
            api(), tokens, store, scheduler, ::resolve, prefs, { auto },
            isLocalDeleted = { it.postId in deletedPosts },
        ).reconcile(force = true)
    }

    private fun changed(file: String): ReconcileResult {
        prefs.map[DriveChangesReconciler.PREF_START_PAGE_TOKEN] = "old"
        prefs.map[DriveChangesReconciler.PREF_EPOCH] = DriveChangesReconciler.RECONCILE_EPOCH
        prefs.map[DriveChangesReconciler.PREF_LAST_MS] = 1L
        changes = """{"removed":false,"file":$file}"""
        return reconcile().also { assertEquals("changes", it.mode) }
    }

    private fun job(id: String = asset) = store.getJob(id)!!

    private fun expect(state: DriveJobState, reason: String?, hidden: Boolean = false) {
        assertEquals(state, job().state)
        assertEquals(reason, job().reason)
        assertEquals(hidden, job().queueHidden)
        // What the scheduler holds and what a restart reads are the same.
        assertEquals(state, scheduler.snapshot().single { it.assetId == asset }.state)
    }

    /** Every line is printed twice; the one that also goes to the log file counts. */
    private fun logged(part: String) = ShadowLog.getLogs()
        .filter { it.type != Log.DEBUG }.map { it.msg.orEmpty() }.filter { part in it }

    @Test
    fun `a file restored from the trash is backed up again after a change`() {
        seed()
        local["101"] = bytes
        assertEquals(0, changed(remote(bytes)).requeued)
        expect(DriveJobState.DONE, "restored")
        assertEquals("drv1", job().driveFileId)
        assertEquals(1, logged("restored asset=").count { it.endsWith("result=ok") })
        assertTrue(logged("illegal_transition").isEmpty())
    }

    @Test
    fun `a record stuck as missing is repaired by the full check and stays so after a restart`() = runBlocking {
        seed()
        files = remote(bytes)
        assertEquals("baseline", reconcile().mode)
        expect(DriveJobState.DONE, "restored")
        val restarted = newScheduler()
        restarted.pauseQueue("user")
        restarted.restoreFromStore()
        restarted.awaitActorIdle()
        assertEquals(DriveJobState.DONE, restarted.snapshot().single().state)
    }

    @Test
    fun `other content is not backed up and never uploaded`() {
        seed(md5 = null)
        local["101"] = bytes
        changed(remote(other))
        expect(DriveJobState.SKIPPED, DriveUploadJob.LOCAL_MD5)
        assertEquals(1, logged("restored asset=").count { it.endsWith("result=differs") })
    }

    @Test
    fun `without a recorded MD5 the file on the phone is compared`() {
        seed(md5 = null)
        local["101"] = bytes
        files = remote(bytes)
        reconcile()
        expect(DriveJobState.DONE, "restored")
        assertEquals(md5(bytes), job().md5)
    }

    @Test
    fun `a released file is compared by its recorded MD5`() {
        seed()
        changed(remote(bytes))
        expect(DriveJobState.DONE, "restored")

        seed()
        scheduler = newScheduler().also { it.pauseQueue("user") }
        changed(remote(other))
        expect(DriveJobState.SKIPPED, DriveUploadJob.LOCAL_MD5)
    }

    @Test
    fun `a difference is not forgotten when the Drive file is trashed and restored`() {
        // The record of a differing file has the MD5 of the Drive file.
        seed(md5 = md5(other), state = DriveJobState.SKIPPED, reason = DriveUploadJob.LOCAL_MD5)
        auto = false
        local["101"] = bytes
        changed(remote(other, trashed = true))
        expect(DriveJobState.CLOUD_MISSING, "cloud_missing")
        assertNull(job().md5)
        changed(remote(other))
        expect(DriveJobState.SKIPPED, DriveUploadJob.LOCAL_MD5)
    }

    @Test
    fun `a released file without a recorded MD5 is unverified and protected`() = runBlocking {
        seed(md5 = null)
        changed(remote(bytes))
        expect(DriveJobState.SKIPPED, DriveUploadJob.UNVERIFIED)
        assertEquals("drv1", job().driveFileId)
        assertTrue("fetching it from Drive stays possible", job().inCloud)

        // No later check, retry or automatic backup uploads it.
        files = remote(bytes)
        prefs.map.clear()
        reconcile()
        scheduler.retry(asset)
        scheduler.retryAllFailed()
        scheduler.enqueue(listOf(job().copy(state = DriveJobState.QUEUED, reason = null)))
        scheduler.awaitActorIdle()
        expect(DriveJobState.SKIPPED, DriveUploadJob.UNVERIFIED)

        // Fetched from Drive and verified, it is backed up.
        store.upsertRemoteMediaCache(DriveCachedRemoteMedia("drv1", asset, 100, md5(bytes)))
        val source = DriveRestoreSource("drv1", asset, "a", md5(bytes), 100, "a.jpg", 1L)
        val file = TransferChannels.AckHistoryFile("j", "202", "xhs", "p1", 1, "main", assetId = asset, driveFileId = "drv1")
        assertEquals(DriveJobState.DONE, DriveRestoreLedger(store).recordRestored(source, file)?.state)
    }

    @Test
    fun `a file of a deleted post is restored out of sight`() {
        seed(reason = DriveUploadJob.DELETED_MISSING, hidden = true)
        deletedPosts.add("p1")
        changed(remote(bytes))
        expect(DriveJobState.DONE, "restored", hidden = true)

        seed(md5 = null)
        scheduler = newScheduler().also { it.pauseQueue("user") }
        changed(remote(bytes))
        expect(DriveJobState.SKIPPED, DriveUploadJob.UNVERIFIED, hidden = true)
    }

    @Test
    fun `a missing backup of a deleted post leaves the queue but not the records`() {
        seed(state = DriveJobState.DONE, reason = null)
        local["101"] = bytes
        deletedPosts.add("p1")
        changed(remote(bytes, trashed = true))
        expect(DriveJobState.CLOUD_MISSING, DriveUploadJob.DELETED_MISSING, hidden = true)
        assertEquals(1, logged("missing_hidden count=1 reason=post_deleted").size)
    }

    @Test
    fun `the first check after the upgrade clears what is left over, once`() {
        seed("xhs:gone#1:main")
        seed("xhs:here#1:main")
        // Marked by an older version, then taken back by the user.
        seed("xhs:back#1:main", reason = DriveUploadJob.DELETED_MISSING)
        deletedPosts.add("gone")
        prefs.map[DriveChangesReconciler.PREF_START_PAGE_TOKEN] = "old"
        prefs.map[DriveChangesReconciler.PREF_EPOCH] = 3L
        prefs.map[DriveChangesReconciler.PREF_LAST_MS] = 1L

        // A failure leaves the version alone, so the next check tries again.
        failListing = true
        assertTrue(runCatching { reconcile() }.isFailure)
        assertEquals(3L, prefs.map[DriveChangesReconciler.PREF_EPOCH])
        assertFalse(job("xhs:gone#1:main").queueHidden)

        failListing = false
        assertEquals("baseline", reconcile().mode)
        assertTrue(job("xhs:gone#1:main").queueHidden)
        assertFalse(job("xhs:here#1:main").queueHidden)
        assertFalse(job("xhs:back#1:main").queueHidden)
        assertEquals("cloud_missing", job("xhs:back#1:main").reason)
        assertEquals("changes", reconcile().mode)

        val done = logged("full_reconcile done").single()
        assertTrue(done, Regex("""full_reconcile done checked=3 restored=0 hidden=1 ms=\d+$""").containsMatchIn(done))
        assertTrue(logged("full_reconcile start").all { it.endsWith("full_reconcile start") })
    }

    @Test
    fun `deleting a post hides its missing backup and an undo shows it again`() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        seed()
        seed("xhs:p1#2:main", hidden = true)
        seed("xhs:keep#1:main")
        val post = listOf("xhs" to "p1")
        // Once with only the store, once with the running scheduler.
        for (running in listOf(null, scheduler.also { it.restoreFromStore(); it.awaitActorIdle() })) {
            DriveUploadChannels.markPostsLocalDeleted(
                context, post, storeOverride = store, schedulerOverride = running, checkAuth = { false },
                startServiceFn = {}, enqueuePostJsonFn = { _, _, _ -> false },
            )
            assertTrue(job().queueHidden)
            assertEquals(DriveJobState.CLOUD_MISSING, job().state)
            assertFalse(job("xhs:keep#1:main").queueHidden)
            // Only the one the user removed can still be backed up again.
            if (running != null) assertEquals(1, running.countCloudMissing("xhs", "p1"))
            DriveUploadChannels.clearPostsLocalDeleted(
                context, post, storeOverride = store, schedulerOverride = running, checkAuth = { false },
                startServiceFn = {}, enqueuePostJsonFn = { _, _, _ -> false },
            )
            assertFalse(job().queueHidden)
            assertEquals("cloud_missing", job().reason)
            assertTrue("removed by the user before", job("xhs:p1#2:main").queueHidden)
        }
    }

    @Test
    fun `a post that was removed for good is not uploaded again until it is saved again`() {
        val db = SQLiteDatabase.create(null)
        db.execSQL("CREATE TABLE history_records(platform TEXT, post_id TEXT, files_json TEXT, is_deleted INTEGER)")
        db.execSQL("CREATE TABLE removed_posts(platform TEXT, post_id TEXT, PRIMARY KEY(platform, post_id))")
        db.execSQL("INSERT INTO removed_posts VALUES('xhs', 'P1')")
        val catalog = DriveHistoryCatalog({
            object : HistoryCatalogSource by SqliteHistoryCatalogSource(RuntimeEnvironment.getApplication(), db) {
                override fun close() = Unit
            }
        })
        fun deleted() = catalog.isLocallyDeleted("xhs", "p1", 1, "main")
        fun trash() {
            scheduler = newScheduler().also { it.pauseQueue("user") }
            seed(state = DriveJobState.DONE, reason = null)
            if (deleted()) deletedPosts.add("p1") else deletedPosts.clear()
            changed(remote(bytes, trashed = true))
        }
        local["101"] = bytes
        trash()
        expect(DriveJobState.CLOUD_MISSING, DriveUploadJob.DELETED_MISSING, hidden = true)

        db.execSQL("DELETE FROM removed_posts")
        db.execSQL("INSERT INTO history_records VALUES('xhs', 'p1', '[]', 0)")
        trash()
        expect(DriveJobState.QUEUED, null)
        // A database without the table is no reason to call a post deleted.
        db.execSQL("DELETE FROM history_records")
        db.execSQL("DROP TABLE removed_posts")
        assertFalse(deleted())
        db.close()
    }
}
