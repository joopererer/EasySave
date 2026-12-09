package com.james.easysave.transfer

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import android.os.Looper
import org.robolectric.Shadows.shadowOf

/**
 * Channel-contract test for the Dart -> native transfer channel (build 105).
 *
 * Single source of truth: `spec/transfer_channel_contract.json`. The Dart
 * `transfer_client_test.dart` drives the real `TransferClient` against a mock
 * messenger and asserts the payload it emits equals the spec; this test feeds
 * the *same* `args` through a real [StandardMethodCodec] envelope into the
 * real [TransferChannels.register] handler and asserts what the handler
 * persisted / derived. Nothing here is hand-constructed any more: the
 * build-104 gap was a native-only test that wrote rows to transfer.db directly
 * and never exercised Dart -> native.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
// The real ackHistoryWritten handler does its DB work on Dispatchers.IO. Robolectric's
// LEGACY SQLite shadow pins each connection to the thread that opened it and throws
// `Illegal connection pointer` when another thread touches it. The handler is exercising
// the production (thread-safe) SQLite via Dispatchers.IO, so use Robolectric's real,
// thread-safe NATIVE SQLite for this contract test instead of changing production code.
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class TransferChannelContractTest {

    private class RecordingMessenger : BinaryMessenger {
        val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler>()
        override fun send(channel: String, message: ByteBuffer?) {}
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}
        override fun makeBackgroundTaskQueue(options: BinaryMessenger.TaskQueueOptions): BinaryMessenger.TaskQueue =
            object : BinaryMessenger.TaskQueue {}
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler != null) handlers[channel] = handler else handlers.remove(channel)
        }
        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
            queue: BinaryMessenger.TaskQueue?,
        ) {
            setMessageHandler(channel, handler)
        }

        /** Encode exactly like the Dart StandardMethodCodec would. */
        fun call(method: String, args: Map<String, Any?>): Any? {
            var answer: Any? = null
            val latch = CountDownLatch(1)
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args))
            message.flip()
            handlers.getValue(TransferChannels.METHOD_CHANNEL_NAME).onMessage(message) { bytes ->
                bytes!!.flip()
                answer = StandardMethodCodec.INSTANCE.decodeEnvelope(bytes)
                latch.countDown()
            }
            val deadline = System.currentTimeMillis() + 5000
            while (latch.count > 0 && System.currentTimeMillis() < deadline) {
                shadowOf(Looper.getMainLooper()).idle()
                Thread.sleep(10)
            }
            assertTrue("channel reply never arrived", latch.count == 0L)
            return answer
        }
    }

    private lateinit var messenger: RecordingMessenger
    private lateinit var store: TransferStore
    private lateinit var spec: JSONObject

    @Before
    fun setUp() {
        val context = RuntimeEnvironment.getApplication()
        // The channel handler asks TransferService for the shared scheduler,
        // whose store is the production db; read through our own handle on
        // the same file to assert the persisted columns.
        store = TransferStore(context, TransferStore.DB_NAME)
        messenger = RecordingMessenger()
        spec = loadSpec()
        // The spec must pin the channel this test registers.
        assertEquals(TransferChannels.METHOD_CHANNEL_NAME, spec.getString("channel"))
        TransferChannels.register(context, messenger)
    }

    @After
    fun tearDown() {
        com.james.easysave.drive.DriveUploadChannels.autoEnqueueHooksForTesting = null
        messenger.handlers.clear()
        val transferField = TransferService::class.java.getDeclaredField("sharedScheduler").apply {
            isAccessible = true
        }
        (transferField.get(TransferService) as? TransferScheduler)?.shutdown()
        transferField.set(TransferService, null)
        val driveField = com.james.easysave.drive.DriveUploadChannels::class.java
            .getDeclaredField("sharedScheduler").apply { isAccessible = true }
        driveField.set(com.james.easysave.drive.DriveUploadChannels, null)
        com.james.easysave.drive.DriveUploadChannels::class.java
            .getDeclaredField("startupReconcileStarted").apply { isAccessible = true }
            .setBoolean(com.james.easysave.drive.DriveUploadChannels, false)
    }

    private fun loadSpec(): JSONObject {
        // Gradle runs unit tests with the module dir as cwd (app/android/app).
        val candidates = listOf(
            File("../../spec/transfer_channel_contract.json"),
            File("../../../spec/transfer_channel_contract.json"),
            File("spec/transfer_channel_contract.json"),
        )
        val file = candidates.firstOrNull { it.isFile }
        assertNotNull("spec/transfer_channel_contract.json not found; tried ${candidates.map { it.path }}", file)
        return JSONObject(file!!.readText())
    }

    /** JSONObject -> the Map<String, Any?> shape the StandardMethodCodec carries. */
    private fun JSONObject.toArgs(): Map<String, Any?> {
        val out = mutableMapOf<String, Any?>()
        for (key in keys()) {
            out[key] = when (val v = get(key)) {
                is JSONObject -> v.toArgs()
                is JSONArray -> (0 until v.length()).map { i ->
                    when (val e = v.get(i)) {
                        is JSONObject -> e.toArgs()
                        else -> e
                    }
                }
                JSONObject.NULL -> null
                else -> v
            }
        }
        return out
    }

    private fun awaitJobRow(jobId: String, timeoutMs: Long = 5000): TransferJob? {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            val job = store.getJob(jobId)
            if (job != null) return job
            Thread.sleep(20)
        }
        return null
    }

    /**
     * enqueue: the explicit identity keys must reach transfer.db and must win
     * over a provenance JSON that says something else (build-104 regression:
     * `auto_enqueue_detail ... with_platform=0 reason=missing_platform_or_post_id`).
     */
    @Test
    fun enqueue_specArgs_persistsIdentityColumns() {
        val enqueue = spec.getJSONObject("enqueue")
        val args = enqueue.getJSONObject("args").toArgs()
        val jobId = args["jobId"] as String
        for (key in enqueue.getJSONArray("requiredKeys").asStrings()) {
            assertTrue("spec requires key `$key` in enqueue args", args.containsKey(key))
        }

        assertEquals(jobId, messenger.call("enqueue", args))

        val row = awaitJobRow(jobId)
        assertNotNull("enqueue did not persist the job", row)
        val expect = enqueue.getJSONObject("expect")
        assertEquals(expect.getString("platform"), row!!.platform)
        assertEquals(expect.getString("postId"), row.postId)
        assertEquals(expect.getInt("itemIndex"), row.itemIndex)
    }

    /**
     * ackHistoryWritten: the per-file payload from the spec must let the native
     * auto-backup build the Drive job even though transfer.db has no platform /
     * post_id for the row (exactly the build-104 log: jobs=3 with_media_id=3
     * with_platform=0).
     */
    @Test
    fun ackHistoryWritten_specArgs_autoEnqueuesFromAckPayload() {
        val context = RuntimeEnvironment.getApplication()
        // Auto-backup on + a "signed in" Drive state so the ack path proceeds
        // to the eligibility loop.
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .edit().putBoolean("flutter.driveAutoBackup", true).commit()
        context.getSharedPreferences("drive_prototype_prefs", Context.MODE_PRIVATE)
            .edit()
            .putString("account_email", "user@example.com")
            .putBoolean("has_drive_scope", true)
            .putBoolean("needs_reauth", false)
            .commit()

        val ack = spec.getJSONObject("ackHistoryWritten")
        val args = ack.getJSONObject("args").toArgs()
        val seed = ack.getJSONObject("dbSeed")
        val jobId = seed.getString("jobId")
        for (key in ack.getJSONArray("requiredFileKeys").asStrings()) {
            val file = (args["files"] as List<*>).first() as Map<*, *>
            assertTrue("spec requires key `$key` in ack files", file.containsKey(key))
        }

        // Seed transfer.db the way the buggy path left it: no platform / no
        // post_id, media id present. Seed through the scheduler's own store,
        // because that is the exact transfer.db handle the real handler reads.
        // (`sharedScheduler` is a JVM-wide singleton, so in a multi-method test
        // it keeps the store opened by the first method's data dir; a freshly
        // constructed TransferStore would point at a different db file.)
        val scheduler = TransferService.getOrCreateScheduler(context)
        val ackStore = scheduler.store
        ackStore.insertOrReplace(
            TransferJob(
                jobId = jobId,
                direction = Direction.DOWNLOAD,
                category = JobCategory.IMAGE,
                batchId = "contract_batch_ack",
                mediaId = seed.getString("mediaId"),
                title = "post_ack.jpg",
                fileSize = seed.getLong("fileSize"),
                platform = null,
                postId = null,
                mime = "image/jpeg",
            ),
        )
        val row = ackStore.getJob(jobId)
        assertNotNull("fixture row must be visible to the scheduler's store", row)
        assertNull("fixture must have no platform in db", row!!.platform)
        assertNull("fixture must have no post id in db", row.postId)

        // Capture what the auto-enqueue hands to the Drive scheduler.
        val enqueued = CopyOnWriteArrayList<com.james.easysave.drive.DriveUploadJob>()
        com.james.easysave.drive.DriveUploadChannels.autoEnqueueHooksForTesting =
            Pair<(android.content.Context) -> Unit, (List<com.james.easysave.drive.DriveUploadJob>) -> Int>(
                { _ -> },
                { jobs ->
                    enqueued.addAll(jobs)
                    jobs.size
                },
            )

        assertEquals(true, messenger.call("ackHistoryWritten", args))

        val deadline = System.currentTimeMillis() + 5000
        while (enqueued.isEmpty() && System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(20)
        }
        assertEquals("ack payload must produce exactly one drive job", 1, enqueued.size)
        val job = enqueued.first()
        val expect = ack.getJSONObject("expect")
        assertEquals(expect.getString("assetId"), job.assetId)
        assertEquals(expect.getString("platform"), job.platform)
        assertEquals(expect.getString("postId"), job.postId)
        assertEquals(expect.getInt("itemIndex"), job.itemIndex)
        assertEquals(expect.getString("role"), job.role)
        assertEquals(expect.getString("mediaId"), job.mediaId)
        assertEquals(seed.getLong("fileSize"), job.expectedSize)
    }

    @Test
    fun cookieLessEnqueueDoesNotMarkRequiresCookieAndUpdateCanClearIt() {
        val context = RuntimeEnvironment.getApplication()
        val scheduler = TransferService.getOrCreateScheduler(context)
        val jobId = "contract_tiktok_photo_nocookie"
        val args = mapOf(
            "jobId" to jobId,
            "direction" to "download",
            "category" to "image",
            "batchId" to "batch_tiktok_photo",
            "fakePlan" to "success",
            "url" to "https://p16-common-sign.tiktokcdn-eu.com/photo.jpg",
            "headers" to mapOf("Referer" to "https://www.tiktok.com/"),
            "allowedCookieDomains" to listOf("tiktok.com"),
            "policyKey" to "tiktok",
        )
        assertEquals(jobId, messenger.call("enqueue", args))

        val metaFile = File(context.filesDir, "transfers/$jobId.meta")
        val initialMeta = TransferMeta.read(metaFile)
        assertNotNull(initialMeta)
        assertEquals(false, initialMeta!!.requiresCookie)

        val cookieArgs = mapOf(
            "jobId" to jobId,
            "url" to "https://v16-webapp-prime.tiktok.com/video.mp4",
            "cookie" to "sessionid=abc",
            "allowedCookieDomains" to listOf("tiktok.com"),
        )
        assertEquals(true, messenger.call("updateUrlAndResume", cookieArgs))
        assertEquals(true, TransferMeta.read(metaFile)!!.requiresCookie)

        val clearArgs = mapOf(
            "jobId" to jobId,
            "url" to "https://p16-common-sign.tiktokcdn-eu.com/photo.jpg",
            "allowedCookieDomains" to emptyList<String>(),
        )
        assertEquals(true, messenger.call("updateUrlAndResume", clearArgs))
        assertEquals(false, TransferMeta.read(metaFile)!!.requiresCookie)

        scheduler.send(SchedulerEvent.Cancel(jobId))
    }

    /**
     * build 138: getJobFileInfo used to SHA-256 the whole .part file on the
     * main thread. The handler now runs on IO and replies through the main
     * looper; the reply shape must stay the same for the self-check page.
     */
    @Test
    fun getJobFileInfo_partFile_isHashedOffMainThread() {
        val context = RuntimeEnvironment.getApplication()
        val jobId = "contract_part_hash"
        val transfersDir = File(context.filesDir, "transfers").apply { mkdirs() }
        val partFile = File(transfersDir, "$jobId.part")
        partFile.writeText("hello")

        val info = messenger.call("getJobFileInfo", mapOf("jobId" to jobId)) as Map<*, *>

        assertEquals(true, info["exists"])
        assertEquals(5L, info["size"])
        assertEquals("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", info["sha256"])
        assertEquals(info["sha256"], info["partSha256"])
        assertEquals(partFile.absolutePath, info["path"])
    }

    @Test
    fun getJobFileInfo_unknownJob_reportsMissing() {
        val info = messenger.call("getJobFileInfo", mapOf("jobId" to "contract_no_such_job")) as Map<*, *>
        assertEquals(mapOf("exists" to false), info)
    }

    @Test
    fun deleteJobFile_removesPartAndMeta() {
        val context = RuntimeEnvironment.getApplication()
        val jobId = "contract_delete_me"
        val transfersDir = File(context.filesDir, "transfers").apply { mkdirs() }
        val partFile = File(transfersDir, "$jobId.part").apply { writeText("partial") }
        val metaFile = File(transfersDir, "$jobId.meta").apply { writeText("{}") }

        assertEquals(true, messenger.call("deleteJobFile", mapOf("jobId" to jobId)))
        assertTrue("part file must be gone", !partFile.exists())
        assertTrue("meta file must be gone", !metaFile.exists())
    }

    @Test
    fun claimMigration_claimsOncePerBatch() {
        assertEquals(false, messenger.call("claimMigration", mapOf("batchId" to "")))
        assertEquals(true, messenger.call("claimMigration", mapOf("batchId" to "contract_mig_batch")))
        assertEquals(false, messenger.call("claimMigration", mapOf("batchId" to "contract_mig_batch")))
    }

    private fun JSONArray.asStrings(): List<String> =
        (0 until length()).map { getString(it) }
}
