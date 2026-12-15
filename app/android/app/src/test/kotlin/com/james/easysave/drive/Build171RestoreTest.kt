package com.james.easysave.drive

import android.content.Context
import com.james.easysave.transfer.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.*
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Build171RestoreTest {
    @Test fun completeLivePhotoRestoresAllThreeRoles() = checkPlan("done", 3)
    @Test fun catalogAndPostJsonResolveSidecarWithoutUploadJob() = checkPlan("indexed", 3)
    @Test fun directoryOnlySidecarUsesTheMainFilename() = checkPlan("directory", 3)
    @Test fun neverGeneratedSidecarRestoresBothMedia() = checkPlan("none", 2)
    @Test fun duplicateMainWithoutPairEvidenceIsRejected() = checkPlan("done", 0, "pair_ambiguous", live = false)
    @Test fun verifiedCoverOnlyReusesOneFileOfThree() = checkPlan("done", 3, cached = true)
    @Test fun verifiedCoverStillRequiresMotionWhenNoSidecarExists() = checkPlan("none", 2, cached = true)
    @Test fun missingVideoRejectsWholeGroupAfterOneLookup() = checkPlan("none", 0, "live_video_missing", missingVideo = true)
    @Test fun missingVideoCanBeRecoveredByOneTargetedLookup() = checkPlan("none", 2, missingVideo = true, found = true)
    @Test fun expectedSidecarRequiresConsentAfterFailedLookup() = checkPlan("missing", 0, "xmp_unavailable")
    @Test fun consentAllowsTwoMediaWhenKnownSidecarIsUnavailable() = checkPlan("missing", 2, consent = true)

    @Test fun twoMemberRestorePublishesBothOriginalsWithoutWaitingForAThird() {
        val ctx = RuntimeEnvironment.getApplication()
        val dir = File(ctx.filesDir, "transfers").apply { mkdirs() }
        val root = File("../../../spec/fixtures/provenance_golden")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val publisher = FakeMediaPublisher()
        TransferStore(ctx).use { store ->
            val jobs = listOf("main", "live_video").mapIndexed { index, role ->
                val photo = index == 0
                val id = "drive-restore-verify-$index"
                val name = if (photo) "original.jpg" else "original.mp4"
                val input = if (photo) "live_1_photo/input.jpg" else "live_1_video/input.mp4"
                val file = File(root, input).copyTo(File(dir, "$id.part"), overwrite = true)
                val mime = if (photo) "image/jpeg" else "video/mp4"
                val source = DriveRestoreSource(role, "xhs:test#1:$role", "account",
                    DriveApiClient.computeFileMd5(file), file.length(), name, 1700000000000L, 2)
                TransferMeta.write(File(dir, "$id.meta"),
                    TransferMeta("", file.length(), mime = mime, driveRestore = source.toJson()))
                TransferJob(id, batchId = "drive-restore-verify", pairId = "live", mime = mime,
                    category = if (photo) JobCategory.IMAGE else JobCategory.LARGE_FILE,
                    totalBytes = file.length(), platform = "xhs", postId = "test", itemIndex = 1)
            }
            val scheduler = TransferScheduler(store, scope = scope, transfersDir = dir, publisher = publisher)
            try {
                scheduler.send(SchedulerEvent.EnqueueRestore(jobs))
                runBlocking {
                    withTimeout(10_000) {
                        while (scheduler.jobsSnapshot.count { it.state.isTerminal } < 2) delay(10)
                    }
                }
                assertEquals(listOf(JobState.DONE, JobState.DONE), scheduler.jobsSnapshot.map { it.state })
                assertEquals(setOf("original.jpg", "original.mp4"), publisher.entries.values.map { it.displayName }.toSet())
                assertTrue(publisher.entries.values.none { it.isPending })
            } finally {
                runBlocking(Dispatchers.IO) {
                    scheduler.shutdown()
                    withTimeout(5_000) { scope.coroutineContext[Job]!!.cancelAndJoin() }
                }
            }
        }
    }

    @Test fun staleMissingStateRequiresVerifiedCatalogBeforeRestoreAck() {
        val ctx = RuntimeEnvironment.getApplication()
        DriveUploadStore(ctx).use { store ->
            val ledger = DriveRestoreLedger(store)
            val source = DriveRestoreSource("old", "xhs:test#1:live_video", "account",
                "900150983cd24fb0d6963f7d28e17f72", 3, "motion.mp4", 1, 2)
            ledger.recordMissing(source)
            val fresh = source.copy(fileId = "new")
            val ack = TransferChannels.AckHistoryFile("job", "media", "xhs", "test", 1, "live_video",
                mimeType = "video/mp4", assetId = fresh.assetId, driveFileId = fresh.fileId)
            assertNull(ledger.recordRestored(fresh, ack))
            store.upsertRemoteMediaCache(DriveCachedRemoteMedia(fresh.fileId, fresh.assetId, 3,
                md5 = fresh.md5, platform = "xhs", postId = "test", role = fresh.role))
            assertNull(ledger.recordRestored(fresh.copy(size = 4), ack))
            assertEquals(DriveJobState.DONE, ledger.recordRestored(fresh, ack)?.state)
            assertEquals("new", store.getJob(fresh.assetId)?.driveFileId)
        }
    }

    @Test fun missingCloudCopiesActuallyReturnToUploadQueueOnlyWithAutoBackup() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        DriveUploadStore(RuntimeEnvironment.getApplication()).use { store ->
            val jobs = listOf("trashed", "not_found", "manual").map {
                DriveUploadJob("xhs:$it#1:main", it, "xhs", it, 1, "main", "test.jpg",
                    "image/jpeg", 1L, 3L, state = DriveJobState.DONE, driveFileId = it)
            }
            jobs.forEach { store.upsertJob(it) }
            val source = ResolvedDriveSource(object : DriveUploadSource {
                override val totalSize = 3L
                override fun openInputStream(offset: Long) = java.io.ByteArrayInputStream(ByteArray(3))
            }, 3L, "image/jpeg", "test.jpg")
            val scheduler = DriveUploadScheduler(store, store, DriveApiClient(),
                object : DriveTokenProvider {
                    override suspend fun getAccessToken() = "token"
                    override suspend fun refreshAccessToken(failedToken: String) = "token"
                }, { source }, object : NetworkCapabilityChecker {
                    override fun isDefaultNetworkValidated() = false
                }, scope)
            try {
                scheduler.snapshot()
                scheduler.pauseQueue("test")
                runBlocking { withTimeout(5000) { scheduler.awaitActorIdle() } }
                val actions = DriveChangesReconciler.handleMissingJobs(jobs.take(2), scheduler, { source }, { true })
                DriveChangesReconciler.handleMissingJobs(jobs.takeLast(1), scheduler, { source }, { false })
                runBlocking { withTimeout(5000) { scheduler.awaitActorIdle() } }
                val queued = scheduler.snapshot().filter { it.state == DriveJobState.QUEUED }
                assertEquals(jobs.take(2).map { it.assetId }.toSet(), queued.map { it.assetId }.toSet())
                for (job in jobs.take(2)) {
                    assertEquals("requeued", actions[job.assetId])
                    val saved = store.getJob(job.assetId)!!
                    assertEquals(DriveJobState.QUEUED, saved.state)
                    assertNull(saved.driveFileId)
                }
                assertEquals(DriveJobState.CLOUD_MISSING, store.getJob(jobs.last().assetId)?.state)
            } finally {
                runBlocking { withTimeout(5000) { scope.coroutineContext[Job]!!.cancelAndJoin() } }
            }
        }
    }

    @Test fun confirmedTrashBlocksTheGroupBeforeEnqueue() = checkPlan("trashed", 0, "remote_trashed")

    private fun checkPlan(xmp: String, count: Int, reason: String? = null,
                          live: Boolean = true, cached: Boolean = false,
                          missingVideo: Boolean = false, found: Boolean = false, consent: Boolean = false) {
        val ctx = RuntimeEnvironment.getApplication()
        ctx.getSharedPreferences("drive_prototype_prefs", Context.MODE_PRIVATE).edit()
            .putString("account_email", "user@example.com").putBoolean("has_drive_scope", true)
            .putBoolean("needs_reauth", false).commit()
        val md5 = "900150983cd24fb0d6963f7d28e17f72"
        DriveUploadStore(ctx).use { db ->
            for ((role, mime) in mapOf("main" to "image/jpeg", "live_video" to "video/mp4", "xmp" to "application/rdf+xml")) {
                if (missingVideo && role == "live_video") continue
                val key = "xhs:test#1:$role"
                if (role != "xmp" || xmp == "done" || xmp == "missing") {
                    db.upsertJob(DriveUploadJob(key, role, "xhs", "test", 1, role, "test.$role",
                        mime, 1L, 3L, state = DriveJobState.DONE, driveFileId = role, md5 = md5))
                } else if (xmp != "none") {
                    db.upsertRemoteMediaCache(DriveCachedRemoteMedia(role, key, 3L, md5 = md5,
                        platform = "xhs", postId = "test"))
                    if (xmp == "indexed") db.upsertPostCache(DriveCachedPost("post", "xhs:test",
                        jsonContent = """{"files":[{"itemIndex":1,"role":"xmp","driveFileId":"xmp","fileName":"test.xmp"}]}""",
                        fetchedAt = 1L))
                }
            }
        }
        val cache = DriveViewCache(File(ctx.cacheDir, "drive_view").apply { mkdirs() })
        if (cached) cache.fileFor("main").writeText("abc")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        TransferStore(ctx).use { store ->
            val scheduler = TransferScheduler(store, scope = scope)
            try {
                val queue = DriveRestoreQueue(ctx, scheduler, { 100000L }, cache)
                val requests = listOf("main", if (live) "live_video" else "main").map {
                    mapOf("platform" to "xhs", "postId" to "test", "itemIndex" to 1,
                        "role" to it, "live" to live, "filename" to "test.jpg", "savedAt" to 1L,
                        "allowMissingXmp" to consent)
                }
                val lookups = mutableListOf<String>()
                val result = runCatching {
                    runBlocking {
                        queue.enqueueVerified(requests, refresh = { asset, _ ->
                            lookups.add(asset)
                            if (found) DriveExistingFile("video", 3L, md5) else null
                        }) { source ->
                            if (xmp == "trashed" && source.role == "main") throw DriveRestoreQueue.Rejected("remote_trashed")
                            source.role != "xmp" || xmp != "missing"
                        }
                    }
                }
                assertEquals(when {
                    missingVideo -> listOf("xhs:test#1:live_video")
                    xmp == "missing" && !consent -> listOf("xhs:test#1:xmp")
                    else -> emptyList()
                }, lookups)
                if (reason != null) {
                    assertEquals(reason, (result.exceptionOrNull() as DriveRestoreQueue.Rejected).code)
                    assertTrue(store.getAllJobs().isEmpty())
                } else {
                    val ids = result.getOrThrow()
                    assertEquals(count, ids.size)
                    val metas = ids.map { TransferMeta.read(File(ctx.filesDir, "transfers/$it.meta"))!! }
                    assertEquals(if (cached) 1 else 0, metas.count { it.localSourcePath != null })
                    assertTrue(metas.all { it.driveRestore!!.getInt("groupSize") == count })
                    if (xmp == "directory") assertEquals("test.main.xmp", metas.last().driveRestore!!.getString("originalName"))
                    assertEquals(listOf("main", "live_video", "xmp").take(count),
                        metas.map { it.driveRestore!!.getString("assetId").substringAfterLast(':') })
                }
            } finally {
                runBlocking(Dispatchers.IO) {
                    scheduler.shutdown()
                    withTimeout(5_000) { scope.coroutineContext[Job]!!.cancelAndJoin() }
                }
            }
        }
    }
}
