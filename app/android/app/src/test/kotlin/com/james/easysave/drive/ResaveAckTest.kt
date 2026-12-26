package com.james.easysave.drive

import android.content.Context
import com.james.easysave.transfer.NetworkCapabilityChecker
import com.james.easysave.transfer.TransferChannels
import com.james.easysave.transfer.TransferStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** The automatic backup of a saved post does not trust a finished record on its own (build 209). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ResaveAckTest {
    private val asset = "xhs:resaved#1:main"

    @Test
    fun `a saved post drops its waiting deletes although its files count as backed up`() = saveAgain(false)

    @Test
    fun `the copy also waits for its check while signed out`() = saveAgain(true)

    private fun saveAgain(needsReauth: Boolean) = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        context.getSharedPreferences("drive_prototype_prefs", Context.MODE_PRIVATE).edit()
            .putString("account_email", "user@example.com")
            .putBoolean("has_drive_scope", true)
            .putBoolean("needs_reauth", needsReauth)
            .commit()
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE).edit()
            .putBoolean("flutter.driveAutoBackup", true)
            .commit()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            TransferStore(context, "resave_t.db").use { transfers ->
                DriveUploadStore(context, "resave_d.db").use { store ->
                    val done = DriveUploadJob(
                        assetId = asset, mediaId = "1", platform = "xhs", postId = "resaved", itemIndex = 1,
                        role = "main", fileName = "a.jpg", mimeType = "image/jpeg", downloadedAt = 1L,
                        expectedSize = 900L, state = DriveJobState.DONE, driveFileId = "old",
                    )
                    store.upsertJob(done)
                    for (target in listOf(asset, "post:xhs:resaved")) {
                        store.upsertJob(
                            done.copy(
                                assetId = "delete:$target", mediaId = target, role = "delete",
                                kind = DriveUploadJob.KIND_DELETE, state = DriveJobState.QUEUED, driveFileId = null,
                            ),
                        )
                    }
                    val sched = DriveUploadScheduler(
                        jobStore = store,
                        folderCache = store,
                        apiClient = DriveApiClient(),
                        tokenProvider = object : DriveTokenProvider {
                            override suspend fun getAccessToken() = "t"
                            override suspend fun refreshAccessToken(failedToken: String) = "t"
                        },
                        mediaResolver = { null },
                        networkChecker = object : NetworkCapabilityChecker {
                            override fun isDefaultNetworkValidated() = false
                        },
                        scope = scope,
                    )
                    sched.pauseQueue("user")
                    sched.send(DriveSchedulerEvent.Restore)
                    sched.awaitActorIdle()
                    DriveUploadChannels.maybeAutoEnqueueFromAck(
                        context = context,
                        jobIds = listOf("resave-job"),
                        store = transfers,
                        ackFiles = listOf(
                            TransferChannels.AckHistoryFile(
                                "resave-job", "2", "xhs", "resaved", 1, "main", mimeType = "image/jpeg",
                            ),
                        ),
                        schedulerOverride = sched,
                        driveStoreOverride = store,
                        sidecarFinder = { _, _ -> null },
                        startServiceFn = {},
                        enqueueFn = { it.size },
                    )
                    sched.awaitActorIdle()
                    assertEquals(DriveJobState.CANCELLED, sched.jobs["delete:$asset"]!!.state)
                    assertEquals(DriveJobState.CANCELLED, sched.jobs["delete:post:xhs:resaved"]!!.state)
                    assertEquals("2", sched.jobs[asset]!!.mediaId)
                    assertEquals(DriveUploadJob.CONFIRM_COPY, store.getJob(asset)!!.reason)
                }
            }
        } finally {
            scope.cancel()
        }
    }
}
