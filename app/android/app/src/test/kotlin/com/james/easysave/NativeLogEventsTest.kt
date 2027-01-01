package com.james.easysave

import android.content.Context
import com.james.easysave.drive.DriveApiClient
import com.james.easysave.drive.DriveChangesReconciler
import com.james.easysave.drive.DriveJobState
import com.james.easysave.drive.DriveLog
import com.james.easysave.drive.DriveSchedulerEvent
import com.james.easysave.drive.DriveTokenProvider
import com.james.easysave.drive.DriveUploadJob
import com.james.easysave.drive.DriveUploadScheduler
import com.james.easysave.drive.DriveUploadStore
import com.james.easysave.drive.ReconcilePrefs
import com.james.easysave.transfer.NetworkCapabilityChecker
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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

/** The key events that ordinary log lines cannot push out (build 221). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class NativeLogEventsTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val log get() = File(context.filesDir, "v16dl.log")
    private val previous get() = File(context.filesDir, "v16dl.log.1")
    private val events get() = File(context.filesDir, "v16dl.log.events")
    private val server = MockWebServer()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "t"
        override suspend fun refreshAccessToken(failedToken: String) = "t"
    }
    private lateinit var store: DriveUploadStore
    private lateinit var handler: BinaryMessenger.BinaryMessageHandler
    private var files = ""

    @Before
    fun setUp() {
        NativeLog.register(
            context,
            object : BinaryMessenger {
                override fun makeBackgroundTaskQueue(options: BinaryMessenger.TaskQueueOptions) =
                    object : BinaryMessenger.TaskQueue {}
                override fun send(channel: String, message: ByteBuffer?) = Unit
                override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
                override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
                    this@NativeLogEventsTest.handler = handler!!
                }
                override fun setMessageHandler(
                    channel: String,
                    handler: BinaryMessenger.BinaryMessageHandler?,
                    taskQueue: BinaryMessenger.TaskQueue?,
                ) = setMessageHandler(channel, handler)
            },
        )
        clearAll()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = MockResponse(
                body = if (request.url.encodedPath.endsWith("/startPageToken")) {
                    """{"startPageToken":"next"}"""
                } else {
                    """{"files":[$files]}"""
                },
            )
        }
        server.start()
        store = DriveUploadStore(context, "events221_${System.nanoTime()}.db")
    }

    @After
    fun tearDown() {
        runBlocking { scope.coroutineContext[Job]!!.cancelAndJoin() }
        store.close()
        server.close()
        clearAll()
    }

    /** Clearing the log keeps the key events, so they are deleted here. */
    private fun clearAll() {
        call("clear")
        events.delete()
    }

    /** What the app gets from the channel that the settings page uses. */
    private fun call(method: String): Any? {
        val done = CountDownLatch(1)
        var reply: ByteBuffer? = null
        val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, null))
        message.flip()
        handler.onMessage(message) { answer ->
            reply = answer
            done.countDown()
        }
        assertTrue(done.await(10, TimeUnit.SECONDS))
        reply!!.flip()
        return StandardMethodCodec.INSTANCE.decodeEnvelope(reply!!)
    }

    private fun recorded(): List<String> {
        NativeLog.flush()
        return if (events.exists()) events.readLines() else emptyList()
    }

    /** The messages without date and tag. */
    private fun messages() = recorded().map { it.substringAfter("[DRIVE] ") }

    private fun api() = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))

    private fun scheduler() = DriveUploadScheduler(
        jobStore = store, folderCache = store, apiClient = api(), tokenProvider = tokens, mediaResolver = { null },
        networkChecker = object : NetworkCapabilityChecker {
            override fun isDefaultNetworkValidated() = true
        },
        scope = scope,
    ).also { it.pauseQueue("user") }

    private fun media(index: Int, state: DriveJobState = DriveJobState.DONE, post: String = "p1") = DriveUploadJob(
        "xhs:$post#$index:main", "$index", "xhs", post, index, "main", "$index.jpg", "image/jpeg", 1L, 100,
        state = state, driveFileId = "drv$index", md5 = "m$index",
    )

    @Test
    fun `the file keeps the newest whole lines within its limit`() {
        val file = Files.createTempDirectory("easysave-events").resolve("events").toFile()
        val writer = NativeLogFileWriter(file)
        for (i in 1..500) {
            writer.appendCapped("event=$i 内容", 2048)
            assertTrue("${file.length()}", file.length() <= 2048)
        }
        val numbers = file.readLines().map { Regex("""event=(\d+) 内容""").matchEntire(it)!!.groupValues[1].toInt() }
        assertEquals((501 - numbers.size..500).toList(), numbers)
        assertTrue("much of it stays: ${file.length()}", file.length() >= 1000)
        assertFalse(File("${file.path}.tmp").exists())
    }

    @Test
    fun `an event has a date and is also in the ordinary log`() {
        DriveLog.event("[DRIVE] sample count=2")
        val line = recorded().single()
        assertTrue(line, Regex("""\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(Z|[+-]\d\d:\d\d) \[EasySaveDrive] \[DRIVE] sample count=2""").matches(line))
        assertEquals(1, log.readLines().count { it.endsWith("[DRIVE] sample count=2") })
        DriveLog.d("[DRIVE] ordinary count=1")
        assertEquals(1, recorded().size)
    }

    @Test
    fun `an id or a link never reaches the file`() {
        DriveLog.event("[DRIVE] sample postId=66c1234500000000 url=https://www.xiaohongshu.com/explore/66c1234500000000?xsec_token=abc")
        val text = recorded().single()
        assertFalse(text, "66c1234500000000" in text || "xsec_token" in text || "explore" in text)
    }

    @Test
    fun `the export has the events, the previous log and the current one in this order`() {
        DriveLog.event("[DRIVE] sample count=2")
        NativeLog.flush()
        previous.writeText("[INFO] [Old] before\n")
        val path = call("export") as String
        val lines = File(path).readLines()
        val titles = lines.withIndex().filter { it.value.startsWith("=====") }
        assertEquals(listOf("key events", "previous log", "current log"), titles.map { it.value.trim('=', ' ') })
        assertTrue(lines[1].endsWith("[DRIVE] sample count=2"))
        assertEquals("[INFO] [Old] before", lines[titles[1].index + 1])
        assertTrue(lines.drop(titles[2].index).any { it.endsWith("[DRIVE] sample count=2") })
    }

    @Test
    fun `the export leaves out what does not exist, and clearing keeps only the key events`() {
        DriveLog.d("[DRIVE] ordinary")
        NativeLog.flush()
        assertEquals("===== current log =====", File(call("export") as String).readLines().first())
        DriveLog.event("[DRIVE] sample count=2")
        NativeLog.flush()
        previous.writeText("old\n")
        val kept = events.readText()
        assertTrue(kept, kept.trimEnd().endsWith("[DRIVE] sample count=2"))
        call("clear")
        assertFalse(previous.exists() || log.exists())
        assertEquals(kept, events.readText())
        assertEquals(listOf("===== key events =====") + kept.lines().dropLast(1), File(call("export") as String).readLines())
        events.delete()
        assertNull(call("export"))
    }

    @Test
    fun `events after clearing follow the earlier ones within the limit`() {
        DriveLog.event("[DRIVE] sample count=1")
        NativeLog.flush()
        call("clear")
        DriveLog.event("[DRIVE] sample count=2")
        assertEquals(listOf("sample count=1", "sample count=2"), messages())
        events.writeText("${"x".repeat(99)}\n".repeat(64 * 1024 / 100))
        call("clear")
        for (i in 3..5) DriveLog.event("[DRIVE] sample count=$i")
        assertEquals((3..5).map { "sample count=$it" }, messages().takeLast(3))
        assertTrue("${events.length()}", events.length() in 20L * 1024..64L * 1024)
    }

    @Test
    fun `deleting the Drive copies of a post is one event`() = runBlocking {
        val scheduler = scheduler()
        for (i in 1..3) {
            store.upsertJob(media(i))
            scheduler.jobs["xhs:p1#$i:main"] = media(i)
            val delete = media(i, DriveJobState.UPLOADING)
                .copy(assetId = "delete:xhs:p1#$i:main", mediaId = "xhs:p1#$i:main", kind = DriveUploadJob.KIND_DELETE)
            scheduler.jobs[delete.assetId] = delete
        }
        for (i in 1..3) {
            assertEquals(emptyList<String>(), messages())
            scheduler.send(DriveSchedulerEvent.WorkerFinished("delete:xhs:p1#$i:main", DriveJobState.DONE))
            scheduler.awaitActorIdle()
        }
        assertEquals(0, store.getAllJobs().count { it.kind == DriveUploadJob.KIND_MEDIA })
        assertEquals(listOf("jobs_removed post=${DriveLog.shortHash("xhs:p1")} count=3 reason=drive_delete"), messages())
    }

    @Test
    fun `clearing the queue tells how many files it forgot`() = runBlocking {
        for (i in 1..2) store.upsertJob(media(i))
        val scheduler = scheduler()
        scheduler.send(DriveSchedulerEvent.ClearAll)
        scheduler.awaitActorIdle()
        assertEquals(listOf("jobs_removed count=2 reason=clear_all"), messages())
    }

    @Test
    fun `a full check records its start, what came back, what was hidden and its end`() = runBlocking {
        store.upsertJob(media(1, DriveJobState.CLOUD_MISSING).copy(reason = "cloud_missing"))
        store.upsertJob(media(2, DriveJobState.CLOUD_MISSING).copy(reason = "cloud_missing"))
        store.upsertJob(media(3, DriveJobState.CLOUD_MISSING, post = "gone").copy(reason = "cloud_missing"))
        files = listOf(1 to "m1", 2 to "other").joinToString(",") { (i, md5) ->
            """{"id":"drv$i","appProperties":{"assetId":"xhs:p1#$i:main","kind":"media"},""" +
                """"size":"100","md5Checksum":"$md5","trashed":false}"""
        }
        val prefs = object : ReconcilePrefs {
            val map = HashMap<String, Any?>()
            override fun getString(key: String) = map[key] as? String
            override fun getLong(key: String, defValue: Long) = map[key] as? Long ?: defValue
            override fun putString(key: String, value: String?) { map[key] = value }
            override fun putLong(key: String, value: Long) { map[key] = value }
        }
        DriveChangesReconciler(
            api(), tokens, store, scheduler(), { null }, prefs, { false }, isLocalDeleted = { it.postId == "gone" },
        ).reconcile(force = true)

        val seen = messages()
        assertEquals(seen.toString(), 4, seen.size)
        assertEquals("full_reconcile start", seen[0])
        assertEquals("restored_total mode=baseline ok=1 differs=1", seen[1])
        assertEquals("missing_hidden count=1 reason=post_deleted", seen[2])
        assertTrue(seen[3], seen[3].startsWith("full_reconcile done checked=3 restored=2 hidden=1 ms="))
    }
}
