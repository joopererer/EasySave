package com.james.easysave.drive

import android.content.Context
import com.james.easysave.transfer.Direction
import com.james.easysave.transfer.JobCategory
import com.james.easysave.transfer.JobState
import com.james.easysave.transfer.TransferJob
import com.james.easysave.transfer.TransferStore
import org.junit.Assert.assertEquals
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
}
