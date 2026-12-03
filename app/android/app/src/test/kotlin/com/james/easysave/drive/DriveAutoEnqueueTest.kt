package com.james.easysave.drive

import android.content.Context
import com.james.easysave.transfer.Direction
import com.james.easysave.transfer.JobCategory
import com.james.easysave.transfer.JobState
import com.james.easysave.transfer.TransferJob
import com.james.easysave.transfer.TransferStore
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveAutoEnqueueTest {

    private fun setupConnectedAuth(context: Context) {
        context.getSharedPreferences("drive_prototype_prefs", Context.MODE_PRIVATE).edit()
            .putString("account_email", "user@example.com")
            .putBoolean("has_drive_scope", true)
            .putBoolean("needs_reauth", false)
            .commit()
    }

    private fun setAutoBackup(context: Context, enabled: Boolean) {
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE).edit()
            .putBoolean("flutter.driveAutoBackup", enabled)
            .commit()
    }

    @Test
    fun `disabled auto backup skips without enqueuing, then immediate enable enqueues`() {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        val store = TransferStore(context, "auto_enq_${System.nanoTime()}.db")
        try {
            store.insertOrReplace(
                TransferJob(
                    jobId = "j_inapp_1",
                    direction = Direction.DOWNLOAD,
                    state = JobState.DONE,
                    category = JobCategory.IMAGE,
                    batchId = "main-1",
                    mediaId = "101",
                    title = "photo_1.jpg",
                    fileSize = 2048L,
                    platform = "xhs",
                    postId = "post_inapp",
                    itemIndex = 1,
                    mime = "image/jpeg",
                ),
            )

            val enqueued = mutableListOf<DriveUploadJob>()
            setAutoBackup(context, false)
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("j_inapp_1"),
                store = store,
                startServiceFn = {},
                enqueueFn = { jobs ->
                    enqueued.addAll(jobs)
                    jobs.size
                },
            )
            assertTrue(enqueued.isEmpty())

            // Toggle enabled: native immediately reads latest value even with .meta deleted
            setAutoBackup(context, true)
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("j_inapp_1"),
                store = store,
                sidecarFinder = { _, _ -> null },
                startServiceFn = {},
                enqueueFn = { jobs ->
                    enqueued.addAll(jobs)
                    jobs.size
                },
            )
            assertEquals(1, enqueued.size)
            assertEquals("xhs:post_inapp#1:main", enqueued.first().assetId)
        } finally {
            store.close()
        }
    }

    @Test
    fun `bubble background download, live photo pair, and C2PA sidecar all auto-enqueue`() {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        setAutoBackup(context, true)
        val store = TransferStore(context, "auto_enq_full_${System.nanoTime()}.db")
        try {
            // Live photo pair (main + live_video) + C2PA sidecar on main
            store.insertOrReplace(
                TransferJob(
                    jobId = "bg_img_1",
                    direction = Direction.DOWNLOAD,
                    state = JobState.DONE,
                    category = JobCategory.IMAGE,
                    batchId = "background-1",
                    pairId = "post_live#1",
                    mediaId = "201",
                    title = "live_1.jpg",
                    fileSize = 4096L,
                    platform = "xhs",
                    postId = "post_live",
                    itemIndex = 1,
                    mime = "image/jpeg",
                ),
            )
            store.insertOrReplace(
                TransferJob(
                    jobId = "bg_vid_1",
                    direction = Direction.DOWNLOAD,
                    state = JobState.DONE,
                    category = JobCategory.LARGE_FILE,
                    batchId = "background-1",
                    pairId = "post_live#1",
                    mediaId = "202",
                    title = "live_1.mp4",
                    fileSize = 8192L,
                    platform = "xhs",
                    postId = "post_live",
                    itemIndex = 1,
                    mime = "video/mp4",
                ),
            )

            val enqueued = mutableListOf<DriveUploadJob>()
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("bg_img_1", "bg_vid_1"),
                store = store,
                sidecarFinder = { _, mId ->
                    if (mId == "201") Triple("301", "live_1.jpg.xmp", 512L) else null
                },
                startServiceFn = {},
                enqueueFn = { jobs ->
                    enqueued.addAll(jobs)
                    jobs.size
                },
            )

            assertEquals(
                listOf(
                    "xhs:post_live#1:main",
                    "xhs:post_live#1:xmp",
                    "xhs:post_live#1:live_video",
                ),
                enqueued.map { it.assetId },
            )
        } finally {
            store.close()
        }
    }

    @Test
    fun `post localDeleted mark and ack clear`() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        val store = DriveUploadStore(context, "post_del_ack_${System.nanoTime()}.db")
        try {
            val deletedJob = DriveUploadJob(
                assetId = "xhs:post_del#1:main",
                mediaId = "501",
                platform = "xhs",
                postId = "post_del",
                itemIndex = 1,
                role = "main",
                fileName = "f1.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 4096L,
                state = DriveJobState.DONE,
                driveFileId = "drv_501",
                md5 = "md5_501",
                localDeletedAt = 1_700_050_000_000L,
            )
            store.upsertJob(deletedJob)
            store.upsertPostMeta(
                DrivePostMeta(
                    postKey = "xhs:post_del",
                    platform = "xhs",
                    postId = "post_del",
                    title = "orig",
                    downloadedAt = 1_700_000_000_000L,
                ),
            )

            val enqueuedReasons = mutableListOf<Triple<String, String, String>>()
            val (marked, enqDel) = DriveUploadChannels.markPostsLocalDeleted(
                context = context,
                posts = listOf("xhs" to "post_del", "xhs" to "never_backed_up"),
                nowMs = 1_700_100_000_000L,
                storeOverride = store,
                checkAuth = { true },
                startServiceFn = {},
                enqueuePostJsonFn = { platform, postId, reason ->
                    enqueuedReasons.add(Triple(platform, postId, reason))
                    true
                },
            )
            assertEquals(1, marked)
            assertEquals(1, enqDel)
            assertEquals(1_700_100_000_000L, store.getPostMeta("xhs:post_del")?.localDeletedAt)
            assertNull(store.getPostMeta("xhs:never_backed_up"))
            assertEquals(listOf(Triple("xhs", "post_del", "content_changed")), enqueuedReasons)

            // Verify generated JSON before re-download carries post-level localDeleted.
            val deletedJson = NativePostJsonBuilder(store, store).build("xhs", "post_del")!!
            assertTrue(deletedJson.contains("\"localDeleted\":true"))

            // Re-download occurs -> ackHistoryWritten updates metadata and calls clearLocalDeletedOnAck.
            // Even when autoBackup is OFF, localDeleted on post & job is cleared and JSON rewrite queues.
            store.upsertPostMeta(
                DrivePostMeta(
                    postKey = "xhs:post_del",
                    platform = "xhs",
                    postId = "post_del",
                    title = "orig",
                    downloadedAt = 1_700_000_000_000L,
                ),
            )
            enqueuedReasons.clear()
            val ackFiles = listOf(
                com.james.easysave.transfer.TransferChannels.AckHistoryFile(
                    jobId = "re_dl_1",
                    mediaId = "502",
                    platform = "xhs",
                    postId = "post_del",
                    itemIndex = 1,
                    role = "main",
                ),
            )
            val (clearedCount, enqClear) = DriveUploadChannels.clearLocalDeletedOnAck(
                context = context,
                postMetas = listOf(
                    DrivePostMeta(
                        postKey = "xhs:post_del",
                        platform = "xhs",
                        postId = "post_del",
                        title = "orig",
                        downloadedAt = 1_700_000_000_000L,
                    ),
                ),
                ackFiles = ackFiles,
                storeOverride = store,
                checkAuth = { true },
                startServiceFn = {},
                enqueuePostJsonFn = { platform, postId, reason ->
                    enqueuedReasons.add(Triple(platform, postId, reason))
                    true
                },
            )
            assertEquals(1, clearedCount)
            assertEquals(1, enqClear)
            assertNull(store.getPostMeta("xhs:post_del")?.localDeletedAt)
            assertNull(store.getJob("xhs:post_del#1:main")?.localDeletedAt)
            assertEquals(listOf(Triple("xhs", "post_del", "content_changed")), enqueuedReasons)

            val clearedJson = NativePostJsonBuilder(store, store).build("xhs", "post_del")!!
            assertTrue(!clearedJson.contains("localDeleted"))
        } finally {
            store.close()
        }
    }

    @Test
    fun `associated ack without transfer row enqueues unless already done`() {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        setAutoBackup(context, true)
        val transferStore = TransferStore(context, "auto_assoc_t_${System.nanoTime()}.db")
        val driveStore = DriveUploadStore(context, "auto_assoc_d_${System.nanoTime()}.db")
        try {
            val ackFiles = listOf(
                com.james.easysave.transfer.TransferChannels.AckHistoryFile(
                    jobId = "assoc:b_assoc_1:b_assoc_1-0",
                    mediaId = "701",
                    platform = "xhs",
                    postId = "post_assoc_701",
                    itemIndex = 1,
                    role = "main",
                    fileName = "post_assoc_701_1.mp4",
                    mimeType = "video/mp4",
                    expectedSize = 3138698L,
                    downloadedAt = 1_700_000_000_000L,
                ),
            )
            val enqueued = mutableListOf<DriveUploadJob>()
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("assoc:b_assoc_1:b_assoc_1-0"),
                store = transferStore,
                ackFiles = ackFiles,
                driveStoreOverride = driveStore,
                sidecarFinder = { _, _ -> null },
                startServiceFn = {},
                enqueueFn = { jobs ->
                    enqueued.addAll(jobs)
                    jobs.size
                },
            )
            assertEquals(1, enqueued.size)
            assertEquals("xhs:post_assoc_701#1:main", enqueued.first().assetId)
            assertEquals("701", enqueued.first().mediaId)
            assertEquals("post_assoc_701_1.mp4", enqueued.first().fileName)
            assertEquals(3138698L, enqueued.first().expectedSize)

            // Mark the item already backed up on Drive; associating it again (even with a
            // refreshed mediaId) must NOT re-enqueue an upload.
            driveStore.upsertJob(
                enqueued.first().copy(
                    state = DriveJobState.DONE,
                    driveFileId = "drv_already_701",
                ),
            )
            enqueued.clear()
            val ackRefreshed = listOf(
                ackFiles.single().copy(mediaId = "702"),
            )
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("assoc:b_assoc_1:b_assoc_1-0"),
                store = transferStore,
                ackFiles = ackRefreshed,
                driveStoreOverride = driveStore,
                sidecarFinder = { _, _ -> null },
                startServiceFn = {},
                enqueueFn = { jobs ->
                    enqueued.addAll(jobs)
                    jobs.size
                },
            )
            assertTrue(enqueued.isEmpty())
            val stored = driveStore.getJob("xhs:post_assoc_701#1:main")!!
            assertEquals(DriveJobState.DONE, stored.state)
            assertEquals("drv_already_701", stored.driveFileId)
            assertEquals("702", stored.mediaId)
        } finally {
            driveStore.close()
            transferStore.close()
        }
    }
}
