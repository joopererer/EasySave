package com.james.easysave.drive

import android.content.Context
import com.james.easysave.transfer.Direction
import com.james.easysave.transfer.DriveRestoreSource
import com.james.easysave.transfer.DriveRestoreQueue
import com.james.easysave.transfer.JobCategory
import com.james.easysave.transfer.JobState
import com.james.easysave.transfer.TransferJob
import com.james.easysave.transfer.TransferChannels
import com.james.easysave.transfer.TransferStore
import com.james.easysave.transfer.TransferScheduler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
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

    @Test
    fun insufficientSpaceDoesNotCreateRestoreJobs() {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        TransferStore(context).use { transfers ->
            val scheduler = TransferScheduler(transfers, scope = scope)
            try {
                DriveUploadStore(context).use { uploads ->
                    uploads.upsertRemoteMediaCache(
                        DriveCachedRemoteMedia(
                            "space-file", "xhs:space-post#1:main", 2048,
                            md5 = "d41d8cd98f00b204e9800998ecf8427e",
                            platform = "xhs", postId = "space-post",
                        )
                    )
                }
                val queue = DriveRestoreQueue(context, scheduler, availableSpace = { 2048 })
                val error = runCatching {
                    queue.enqueue(listOf(mapOf(
                        "platform" to "xhs", "postId" to "space-post", "itemIndex" to 1,
                        "role" to "main", "filename" to "original.jpg", "savedAt" to 1L,
                    )))
                }.exceptionOrNull()
                assertEquals("storage_full", (error as DriveRestoreQueue.Rejected).code)
                assertTrue(transfers.getAllJobs().none { it.jobId.startsWith("drive-restore-") })
            } finally {
                scheduler.shutdown()
                scope.cancel()
            }
        }
    }

    @Test
    fun restoredCloudOnlyAssetIsNotUploadedByHistoryAck() {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        setAutoBackup(context, true)
        val ack = TransferChannels.AckHistoryFile(
            "restore-job", "new-media-id", "xhs", "restore-post", 1, "main",
            mimeType = "image/jpeg",
            assetId = "xhs:restore-post#1:main",
            driveFileId = "drive-file",
        )
        val source = DriveRestoreSource(
            "drive-file", "xhs:restore-post#1:main", "account",
            "d41d8cd98f00b204e9800998ecf8427e", 0, "original.jpg", 1700000000000L,
        )
        TransferStore(context).use { transfers ->
            DriveUploadStore(context).use { uploads ->
                val ledger = DriveRestoreLedger(uploads)
                assertNull(ledger.recordRestored(source, ack.copy(assetId = "different")))
                assertNull(ledger.recordRestored(source, ack.copy(driveFileId = "different")))
                assertNull(uploads.getJob(source.assetId))
                assertEquals(DriveJobState.DONE, ledger.recordRestored(source, ack)?.state)
                val enqueued = mutableListOf<DriveUploadJob>()
                DriveUploadChannels.maybeAutoEnqueueFromAck(
                    context, listOf(ack.jobId), transfers,
                    ackFiles = listOf(ack),
                    driveStoreOverride = uploads,
                    sidecarFinder = { _, _ -> null },
                    startServiceFn = {},
                    enqueueFn = { jobs -> enqueued.addAll(jobs); jobs.size },
                )
                assertTrue(enqueued.isEmpty())
                assertEquals(ack.mediaId, uploads.getJob(source.assetId)?.mediaId)
                assertEquals(source.fileId, uploads.getJob(source.assetId)?.driveFileId)
                assertNull(ledger.recordMissing(source.copy(fileId = "stale-file")))
                assertEquals(DriveJobState.CLOUD_MISSING, ledger.recordMissing(source)?.state)
                val redownload = ack.copy(jobId = "original-source-download", assetId = null, driveFileId = null)
                DriveUploadChannels.maybeAutoEnqueueFromAck(
                    context, listOf(redownload.jobId), transfers,
                    ackFiles = listOf(redownload),
                    driveStoreOverride = uploads,
                    sidecarFinder = { _, _ -> null },
                    startServiceFn = {},
                    enqueueFn = { jobs -> enqueued.addAll(jobs); jobs.size },
                )
                assertEquals(source.assetId, enqueued.single().assetId)
                assertNull(enqueued.single().driveFileId)
            }
        }
    }

    @Test
    fun missingCloudOnlyAssetStopsUsingTheRemoteCache() {
        val context = RuntimeEnvironment.getApplication()
        val source = DriveRestoreSource(
            "missing-file", "xhs:missing-post#2:main", "account",
            "d41d8cd98f00b204e9800998ecf8427e", 0, "original.jpg", 1700000000000L,
        )
        DriveUploadStore(context).use { uploads ->
            uploads.upsertRemoteMediaCache(
                DriveCachedRemoteMedia(
                    source.fileId, source.assetId, source.size,
                    platform = "xhs", postId = "missing-post", itemIndex = 2,
                )
            )
            val missing = DriveRestoreLedger(uploads).recordMissing(source)
            assertEquals(DriveJobState.CLOUD_MISSING, missing?.state)
            assertEquals(DriveJobState.CLOUD_MISSING, uploads.getJob(source.assetId)?.state)
            assertTrue(uploads.getAllRemoteMediaCaches().none { it.driveFileId == source.fileId })
        }
    }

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

    @Test
    fun freedCloudOnlyFilesKeepDriveUploadDbUnchangedAcrossAckAndReconcile() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        setAutoBackup(context, true)
        val drivePrefs = context.getSharedPreferences("easysave_drive", Context.MODE_PRIVATE)
        drivePrefs.edit().putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_freed_1").apply()

        val driveStore = DriveUploadStore(context, "auto_freed_d_${System.nanoTime()}.db")
        val transferStore = TransferStore(context, "auto_freed_t_${System.nanoTime()}.db")
        try {
            val doneJob = DriveUploadJob(
                assetId = "xhs:p_freed_ack#1:main",
                mediaId = "501",
                platform = "xhs",
                postId = "p_freed_ack",
                itemIndex = 1,
                role = "main",
                fileName = "freed_1.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 4096L,
                state = DriveJobState.DONE,
                driveFileId = "drv_freed_501",
            )
            driveStore.upsertJob(doneJob)
            val beforeSnapshot = driveStore.getAllJobs()

            // 1. Simulate maybeAutoEnqueueFromAck when file is still freed (cloudOnly, empty mediaId).
            val ackFiles = listOf(
                com.james.easysave.transfer.TransferChannels.AckHistoryFile(
                    jobId = "assoc:b_freed:b_freed-0",
                    mediaId = "",
                    platform = "xhs",
                    postId = "p_freed_ack",
                    itemIndex = 1,
                    role = "main",
                    fileName = "freed_1.jpg",
                    mimeType = "image/jpeg",
                    expectedSize = 4096L,
                    downloadedAt = 1_700_000_000_000L,
                ),
            )
            val enqueued = mutableListOf<DriveUploadJob>()
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("assoc:b_freed:b_freed-0"),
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
            assertTrue(enqueued.isEmpty())

            // 2. Simulate DriveChangesReconciler.reconcile with the cloud file still intact.
            val server = mockwebserver3.MockWebServer()
            server.start()
            try {
                server.enqueue(
                    mockwebserver3.MockResponse.Builder()
                        .code(200)
                        .body("""{"newStartPageToken":"tok_freed_2","changes":[{"fileId":"drv_freed_501","removed":false,"file":{"id":"drv_freed_501","name":"freed_1.jpg","size":"4096","md5Checksum":"abc","trashed":false,"appProperties":{"kind":"media","assetId":"xhs:p_freed_ack#1:main","platform":"xhs","postId":"p_freed_ack","itemIndex":"1","role":"main"}}}]}""")
                        .build(),
                )
                val api = DriveApiClient(
                    apiBaseUrl = server.url("/"),
                    uploadBaseUrl = server.url("/"),
                )
                val tokens = object : DriveTokenProvider {
                    override suspend fun getAccessToken() = "tok"
                    override suspend fun refreshAccessToken(failedToken: String) = "tok"
                }
                val sink = object : ReconcileJobSink {
                    override fun markJobState(
                        assetId: String,
                        state: DriveJobState,
                        reason: String?,
                        driveFileId: String?,
                        sessionUri: String?,
                    ): DriveUploadJob? {
                        val existing = driveStore.getJob(assetId) ?: return null
                        val updated = existing.copy(
                            state = state,
                            reason = reason,
                            driveFileId = driveFileId,
                            sessionUri = sessionUri,
                        )
                        driveStore.upsertJob(updated)
                        return updated
                    }

                    override fun kick() {}
                }
                val reconciler = DriveChangesReconciler(
                    api = api,
                    tokenProvider = tokens,
                    jobStore = driveStore,
                    scheduler = sink,
                    mediaResolver = { null },
                    prefs = SharedPreferencesReconcilePrefs(drivePrefs),
                    autoBackup = { true },
                )
                val recRes = reconciler.reconcile(force = true)
                assertEquals(0, recRes.missing)
                assertEquals(0, recRes.requeued)
                assertTrue(enqueued.isEmpty())
            } finally {
                server.close()
            }

            // 3. drive_upload.db content is 100% identical (including mediaId).
            val afterSnapshot = driveStore.getAllJobs()
            assertEquals(beforeSnapshot, afterSnapshot)
        } finally {
            driveStore.close()
            transferStore.close()
        }
    }

    @Test
    fun restoredFileAckRefreshesMediaIdWithoutRequeue() {
        val context = RuntimeEnvironment.getApplication()
        setupConnectedAuth(context)
        setAutoBackup(context, true)

        val driveStore = DriveUploadStore(context, "auto_restored_d_${System.nanoTime()}.db")
        val transferStore = TransferStore(context, "auto_restored_t_${System.nanoTime()}.db")
        try {
            val doneJob = DriveUploadJob(
                assetId = "xhs:p_restored_ack#1:main",
                mediaId = "501",
                platform = "xhs",
                postId = "p_restored_ack",
                itemIndex = 1,
                role = "main",
                fileName = "restored_1.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 4096L,
                state = DriveJobState.DONE,
                driveFileId = "drv_freed_501",
            )
            driveStore.upsertJob(doneJob)
            val beforeSnapshot = driveStore.getAllJobs()

            val ackFiles = listOf(
                com.james.easysave.transfer.TransferChannels.AckHistoryFile(
                    jobId = "assoc:b_restored:b_restored-0",
                    mediaId = "502",
                    platform = "xhs",
                    postId = "p_restored_ack",
                    itemIndex = 1,
                    role = "main",
                    fileName = "restored_1.jpg",
                    mimeType = "image/jpeg",
                    expectedSize = 4096L,
                    downloadedAt = 1_700_000_000_000L,
                ),
            )
            val enqueued = mutableListOf<DriveUploadJob>()
            DriveUploadChannels.maybeAutoEnqueueFromAck(
                context = context,
                jobIds = listOf("assoc:b_restored:b_restored-0"),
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
            assertTrue(enqueued.isEmpty())

            val afterSnapshot = driveStore.getAllJobs()
            assertEquals(1, afterSnapshot.size)
            assertEquals(DriveJobState.DONE, afterSnapshot.single().state)
            assertEquals("drv_freed_501", afterSnapshot.single().driveFileId)
            assertEquals("502", afterSnapshot.single().mediaId)
            assertEquals(
                beforeSnapshot.single().copy(
                    mediaId = "502",
                    updatedAt = afterSnapshot.single().updatedAt,
                ),
                afterSnapshot.single(),
            )
        } finally {
            driveStore.close()
            transferStore.close()
        }
    }

    @Test
    fun handleMissingJobsRequeuesWhenAutoBackupAndLocalPresent() {
        val context = RuntimeEnvironment.getApplication()
        val driveStore = DriveUploadStore(context, "missing_requeue_${System.nanoTime()}.db")
        try {
            val doneJob = DriveUploadJob(
                assetId = "xhs:p_trashed#1:main",
                mediaId = "701",
                platform = "xhs",
                postId = "p_trashed",
                itemIndex = 1,
                role = "main",
                fileName = "t_1.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 4096L,
                state = DriveJobState.DONE,
                driveFileId = "drv_trashed_701",
            )
            driveStore.upsertJob(doneJob)
            var kicked = 0
            val scheduler = object : ReconcileJobSink {
                override fun markJobState(
                    assetId: String,
                    state: DriveJobState,
                    reason: String?,
                    driveFileId: String?,
                    sessionUri: String?,
                ): DriveUploadJob? {
                    val cur = driveStore.getJob(assetId) ?: return null
                    val updated = cur.copy(
                        state = state,
                        reason = reason,
                        driveFileId = driveFileId,
                        sessionUri = sessionUri,
                        updatedAt = System.currentTimeMillis(),
                    )
                    driveStore.upsertJob(updated)
                    return updated
                }

                override fun registerAdopted(job: DriveUploadJob): Boolean = false
                override fun kick() {
                    kicked++
                }
            }

            val actions = DriveChangesReconciler.handleMissingJobs(
                missing = listOf(doneJob),
                scheduler = scheduler,
                mediaResolver = { mediaId ->
                    if (mediaId == "701") {
                        ResolvedDriveSource(
                            source = object : DriveUploadSource {
                                override val totalSize: Long = 4096L
                                override fun openInputStream(offset: Long) =
                                    java.io.ByteArrayInputStream(ByteArray(0))
                            },
                            size = 4096L,
                            mimeType = "image/jpeg",
                            fileName = "t_1.jpg",
                        )
                    } else {
                        null
                    }
                },
                autoBackup = { true },
            )

            assertEquals("requeued", actions[doneJob.assetId])
            assertEquals(1, kicked)
            val updated = driveStore.getJob(doneJob.assetId)!!
            assertEquals(DriveJobState.QUEUED, updated.state)
            assertNull(updated.driveFileId)
            assertNull(updated.reason)
        } finally {
            driveStore.close()
        }
    }

    @Test
    fun handleMissingJobsMarksCloudMissingWhenAutoBackupOff() {
        val context = RuntimeEnvironment.getApplication()
        val driveStore = DriveUploadStore(context, "missing_mark_${System.nanoTime()}.db")
        try {
            val doneJob = DriveUploadJob(
                assetId = "xhs:p_trashed_off#1:main",
                mediaId = "702",
                platform = "xhs",
                postId = "p_trashed_off",
                itemIndex = 1,
                role = "main",
                fileName = "t_2.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 4096L,
                state = DriveJobState.DONE,
                driveFileId = "drv_trashed_702",
            )
            driveStore.upsertJob(doneJob)
            var kicked = 0
            val scheduler = object : ReconcileJobSink {
                override fun markJobState(
                    assetId: String,
                    state: DriveJobState,
                    reason: String?,
                    driveFileId: String?,
                    sessionUri: String?,
                ): DriveUploadJob? {
                    val cur = driveStore.getJob(assetId) ?: return null
                    val updated = cur.copy(
                        state = state,
                        reason = reason,
                        driveFileId = driveFileId,
                        sessionUri = sessionUri,
                        updatedAt = System.currentTimeMillis(),
                    )
                    driveStore.upsertJob(updated)
                    return updated
                }

                override fun registerAdopted(job: DriveUploadJob): Boolean = false
                override fun kick() {
                    kicked++
                }
            }

            val actions = DriveChangesReconciler.handleMissingJobs(
                missing = listOf(doneJob),
                scheduler = scheduler,
                mediaResolver = { null },
                autoBackup = { false },
            )

            assertEquals("marked", actions[doneJob.assetId])
            assertEquals(0, kicked)
            val updated = driveStore.getJob(doneJob.assetId)!!
            assertEquals(DriveJobState.CLOUD_MISSING, updated.state)
            assertEquals("cloud_missing", updated.reason)
            assertNull(updated.driveFileId)
        } finally {
            driveStore.close()
        }
    }
}
