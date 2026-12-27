package com.james.easysave.drive

import com.james.easysave.provenance.ProvenanceEmbedder
import com.james.easysave.provenance.ProvenanceReader
import com.james.easysave.provenance.ProvenanceRecord
import com.james.easysave.transfer.DriveRestoreSource
import com.james.easysave.transfer.FakeMediaPublisher
import com.james.easysave.transfer.FinalizeOutcome
import com.james.easysave.transfer.NetworkCapabilityChecker
import com.james.easysave.transfer.PairFinalizeItem
import com.james.easysave.transfer.PairFinalizeOutcome
import com.james.easysave.transfer.TransferFinalizer
import com.james.easysave.transfer.TransferJob
import com.james.easysave.transfer.TransferMeta
import com.james.easysave.transfer.TransferStore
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
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest

/** Drive keeps the file from before the source information was added; the phone has the one after. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ContentLink212Test {
    private val asset = "xhs:p1#1:main"
    private val server = MockWebServer()
    private val methods = java.util.Collections.synchronizedList(mutableListOf<String>())
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val context get() = RuntimeEnvironment.getApplication()
    private val golden = listOf("../../../spec", "../../spec", "../spec", "spec", "../../../../spec")
        .map { File(it, "fixtures/provenance_golden") }.first { it.exists() }
    private val original = File(golden, "jpeg_1_no_metadata/input.jpg").readBytes()
    private val video = File(golden, "mp4_1_no_xmp/input.mp4").readBytes()
    private val source = mapOf(
        "assetId" to "01960000-0000-7000-8000-000000000212", "capturedAt" to "2026-12-27T00:00:00Z",
        "capturedBy" to "EasySave/1.20.0", "metadataDate" to "2026-12-27T00:00:00Z", "platform" to "xhs",
    )
    private lateinit var written: ByteArray
    private lateinit var dir: File
    private lateinit var store: DriveUploadStore
    private lateinit var scheduler: DriveUploadScheduler
    private var local: ByteArray? = null

    private fun md5(bytes: ByteArray) =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun embed(bytes: ByteArray, name: String): ByteArray {
        val file = File(dir, name).apply { writeBytes(bytes) }
        return ByteArrayOutputStream().also { ProvenanceEmbedder.embedToStream(file, it, ProvenanceRecord.fromMap(source)) }.toByteArray()
    }

    private fun resolve(bytes: ByteArray) = ResolvedDriveSource(
        object : DriveUploadSource {
            override val totalSize = bytes.size.toLong()
            override fun openInputStream(offset: Long) = ByteArrayInputStream(bytes, offset.toInt(), bytes.size)
        },
        bytes.size.toLong(), "image/jpeg", "a.jpg", modifiedAt = 5L,
    )

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    @Before
    fun setUp() {
        dir = File.createTempFile("link212", "").apply { delete(); mkdirs() }
        written = embed(original, "in.jpg")
        local = written
        val remote = """{"id":"drv1","appProperties":{"assetId":"$asset","kind":"media"},""" +
            """"size":"${original.size}","md5Checksum":"${md5(original)}","trashed":false}"""
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                methods.add(request.method)
                return MockResponse(
                    body = if (request.url.encodedPath.endsWith("/startPageToken")) {
                        """{"startPageToken":"next"}"""
                    } else {
                        """{"files":[$remote]}"""
                    },
                )
            }
        }
        server.start()
        store = DriveUploadStore(context, "link212.db")
        scheduler = DriveUploadScheduler(
            jobStore = store, folderCache = store, apiClient = api(), tokenProvider = tokens,
            mediaResolver = { local?.let(::resolve) },
            networkChecker = object : NetworkCapabilityChecker { override fun isDefaultNetworkValidated() = true },
            scope = scope, initialWifiOnly = false,
        )
    }

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        assertTrue("nothing is written to Drive", methods.all { it == "GET" })
        store.close()
        server.close()
        dir.deleteRecursively()
    }

    private fun job(state: DriveJobState) = DriveUploadJob(
        asset, "101", "xhs", "p1", 1, "main", "a.jpg", "image/jpeg", 1L, original.size.toLong(),
        state = state, driveFileId = if (state == DriveJobState.QUEUED) null else "drv1",
        md5 = if (state == DriveJobState.QUEUED) null else md5(original), queueHidden = true,
    )

    private fun link(id: String = asset, from: ByteArray = original, to: ByteArray = written) =
        ContentLink(id, md5(from), from.size.toLong(), md5(to), to.size.toLong())

    private fun check() = runBlocking {
        DriveAdoptionCheck(store, scheduler, { local?.let(::resolve) }, { false }).run()
    }

    @Test
    fun linksAreKept_andOnlySensibleOnes() {
        assertTrue(store.putContentLink(link()))
        assertEquals(link(), store.contentLink(asset))
        assertEquals(setOf(md5(written)), store.writtenVersions(md5(original), written.size.toLong()))
        assertFalse(store.putContentLink(link(to = original)))
        assertFalse(store.putContentLink(link().copy(originalMd5 = "x")))
        assertFalse(store.putContentLink(link().copy(assetId = "")))
        // Written to a second time: Drive still has the first version.
        val again = written + ByteArray(9)
        assertTrue(store.putContentLink(link(from = written, to = again)))
        assertEquals(link(to = again), store.contentLink(asset))
    }

    @Test
    fun aLinkNamesOneExactFile() {
        // Without any source information in it, only the link can tell.
        val other = ByteArray(300) { 4 }
        fun same(phone: ByteArray, backup: ByteArray) =
            sameAsBackup(resolve(phone).source, phone.size.toLong(), md5(backup), backup.size.toLong(), store)
        val backup = ByteArray(200) { 4 }
        assertFalse(same(other, backup))
        store.putContentLink(link(from = backup, to = other))
        assertTrue(same(other, backup))
        assertFalse(same(ByteArray(300) { 5 }, backup))
        assertFalse(same(other, ByteArray(200) { 6 }))
    }

    @Test
    fun postDataCarriesTheLink_andAReinstallReadsItBack() {
        store.upsertJob(job(DriveJobState.DONE))
        fun build() = NativePostJsonBuilder(store, store, { emptyList() }).build("xhs", "p1")!!
        assertFalse(build().contains(NativePostJsonBuilder.CONTENT_LINK))
        store.putContentLink(link())
        val json = build()
        val file = JSONObject(json).getJSONArray("files").getJSONObject(0)
        assertEquals("the backup itself is still named", md5(original), file.getString("md5"))
        assertEquals(md5(written), file.getJSONObject(NativePostJsonBuilder.CONTENT_LINK).getString("writtenMd5"))

        DriveUploadStore(context, "fresh212.db").use { fresh ->
            fresh.upsertPostCache(DriveCachedPost("post1", "xhs:p1", null, null, json, 1L))
            assertEquals(link(), fresh.contentLink(asset))
            // What this phone noted itself is newer.
            val newer = link(to = written + ByteArray(5))
            fresh.putContentLink(newer)
            fresh.upsertPostCache(DriveCachedPost("post1", "xhs:p1", null, null, json, 2L))
            assertEquals(newer, fresh.contentLink(asset))
        }

        // A later upload replaced the backup: the link no longer describes it.
        store.upsertJob(job(DriveJobState.DONE).copy(md5 = md5(written)))
        assertFalse(build().contains(NativePostJsonBuilder.CONTENT_LINK))
    }

    @Test
    fun aRecordAdoptedAfterAReinstallIsRecognised() {
        val adopted = job(DriveJobState.DONE).copy(reason = "adopted").comparedBySize(written.size.toLong())
        assertEquals("local_larger", adopted.reason)
        scheduler.registerAdopted(adopted)
        assertTrue(check())
        assertEquals(DriveJobState.DONE, store.getJob(asset)!!.state)
        assertEquals("adopted", store.getJob(asset)!!.reason)
        assertFalse("nothing left", check())
    }

    @Test
    fun aFileThatReallyDiffersStaysMarked() {
        local = written.also { it[it.size - 3] = (it[it.size - 3] + 1).toByte() }
        scheduler.registerAdopted(job(DriveJobState.DONE).copy(reason = "adopted").comparedBySize(written.size.toLong()))
        assertFalse(check())
        assertEquals("local_larger", store.getJob(asset)!!.reason)
    }

    @Test
    fun aQueuedFileIsOnlyLinkedToItsBackup() {
        scheduler.enqueue(listOf(job(DriveJobState.QUEUED)))
        val end = System.currentTimeMillis() + 10_000
        while (store.getJob(asset)?.state?.isTerminal != true && System.currentTimeMillis() < end) Thread.sleep(10)
        val done = store.getJob(asset)!!
        assertEquals(DriveJobState.DONE, done.state)
        assertEquals("drv1", done.driveFileId)
        assertEquals(md5(original), done.md5)
        assertEquals("the size on Drive", original.size.toLong(), done.expectedSize)
    }

    @Test
    fun reconciliationDoesNotMarkIt() {
        // An outdated record makes the reconciliation compare again.
        store.upsertJob(job(DriveJobState.DONE).copy(expectedSize = 70, md5 = null))
        val prefs = object : ReconcilePrefs {
            override fun getString(key: String): String? = null
            override fun getLong(key: String, defValue: Long) = defValue
            override fun putString(key: String, value: String?) = Unit
            override fun putLong(key: String, value: Long) = Unit
        }
        val result = runBlocking {
            DriveChangesReconciler(
                api(), tokens, store, scheduler, { local?.let(::resolve) }, prefs, { true },
                localFacts = { _, _, _, _ -> LocalMediaLookup(null, true) },
            ).reconcile(force = true)
        }
        assertEquals(listOf(0, 0, 0), listOf(result.differing, result.missing, result.requeued))
        assertEquals(DriveJobState.DONE, store.getJob(asset)!!.state)
    }

    // Restored files.

    private val added = mutableListOf<ContentLink>()

    private fun <T> background(block: () -> T): T {
        var result: Result<T>? = null
        kotlin.concurrent.thread { result = runCatching(block) }.join()
        return result!!.getOrThrow()
    }

    private fun restored(role: String, bytes: ByteArray, mime: String, group: Int, provenance: Map<String, Any?>?): PairFinalizeItem {
        val part = File(dir, "$role.part").apply { writeBytes(bytes) }
        val from = DriveRestoreSource(
            "drv-$role", "xhs:p1#1:$role", "account", md5(bytes), bytes.size.toLong(),
            "saved.${if (role == "main") "jpg" else "mp4"}", 1700000000000L, groupSize = group,
        )
        return PairFinalizeItem(
            TransferJob("job-$role", totalBytes = part.length()),
            TransferMeta("", part.length(), mime = mime, provenance = provenance, driveRestore = from.toJson()), part,
        )
    }

    private fun finalizer(publisher: FakeMediaPublisher, transfers: TransferStore) =
        TransferFinalizer(dir, transfers, publisher) { added.add(it) }

    @Test
    fun aRestoredFileGetsTheMissingInformation_andKeepsTheNameOfItsBackup() {
        TransferStore(context, "restore212.db").use { transfers ->
            val publisher = FakeMediaPublisher()
            val item = restored("main", original, "image/jpeg", 1, source)
            transfers.insertOrReplace(item.job)
            val outcome = background { finalizer(publisher, transfers).execute(item.job, item.meta, item.partFile) }
            assertTrue("$outcome", outcome is FinalizeOutcome.Success)
            val saved = publisher.entries.values.single().data!!
            assertArrayEquals(written, saved)
            assertEquals(listOf(link()), added)
            // The history and the backup record compare with Drive.
            val media = (outcome as FinalizeOutcome.Success).publishedMedia
            assertEquals(md5(original) to original.size.toLong(), media.md5 to media.size)
        }
    }

    @Test
    fun filesWithInformationOrWithoutARequestAreRestoredAsTheyAre() {
        for ((bytes, provenance) in listOf(written to source, original to null)) {
            TransferStore(context, "restore212b.db").use { transfers ->
                val publisher = FakeMediaPublisher()
                val item = restored("main", bytes, "image/jpeg", 1, provenance)
                transfers.insertOrReplace(item.job)
                val outcome = background { finalizer(publisher, transfers).execute(item.job, item.meta, item.partFile) }
                assertTrue("$outcome", outcome is FinalizeOutcome.Success)
                assertArrayEquals(bytes, publisher.entries.values.single().data)
            }
        }
        assertTrue(added.isEmpty())
    }

    @Test
    fun bothFilesOfALivePhotoGetIt() {
        TransferStore(context, "restore212c.db").use { transfers ->
            val publisher = FakeMediaPublisher()
            val items = listOf(
                restored("main", original, "image/jpeg", 2, source),
                restored("live_video", video, "video/mp4", 2, source),
            )
            items.forEach { transfers.insertOrReplace(it.job) }
            val outcome = background { finalizer(publisher, transfers).executePair(items) }
            assertTrue("$outcome", outcome is PairFinalizeOutcome.Success)
            assertEquals(listOf("xhs:p1#1:main", "xhs:p1#1:live_video"), added.map { it.assetId })
            for (entry in publisher.entries.values) {
                val file = File(dir, entry.displayName).apply { writeBytes(entry.data!!) }
                assertEquals(source["assetId"], ProvenanceReader.readProvenance(file)?.assetId)
            }
            assertEquals(listOf(md5(original), md5(video)), items.map { it.job.md5 })
        }
    }
}
