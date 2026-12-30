package com.james.easysave.drive

import android.content.SharedPreferences

/** Result of one reconciliation pass (for the channel + the [DRIVE] reconcile log). */
data class ReconcileResult(
    val mode: String,
    val checked: Int,
    val missing: Int,
    val requeued: Int,
    /** Media files the Drive baseline listed (build 110). */
    val driveListed: Int = 0,
    /** Drive-only files re-registered locally as done (build 110, Drive -> local). */
    val adopted: Int = 0,
    /** Drive-only files with no matching post/file in history (counted, not registered). */
    val orphan: Int = 0,
    /** build 111 orphan split: no history record for the post at all. */
    val orphanNoPost: Int = 0,
    /** build 111 orphan split: the post is known but has no such item/role file. */
    val orphanNoItem: Int = 0,
    /** build 111 orphan split: assetId / props too broken to resolve. */
    val orphanBadAssetId: Int = 0,
    /** Backed-up files whose Drive content is no longer the local one. */
    val differing: Int = 0,
)

/** This job, no longer backed up: [remote] has other content. Keeps describing the Drive file. */
internal fun DriveUploadJob.differing(reason: String, remote: DriveApiClient.DriveRemoteMedia) = copy(
    state = DriveJobState.SKIPPED,
    reason = reason,
    driveFileId = remote.fileId,
    expectedSize = if (remote.size > 0) remote.size else expectedSize,
    md5 = remote.md5Checksum ?: md5,
    sessionUri = null,
    queueHidden = false,
    uploadSuccessAt = null,
    uploadSuccessAccount = null,
    uploadSuccessFileId = null,
    uploadSuccessMd5 = null,
    uploadSuccessSize = null,
    needsCheck = false,
)

/** This missing backup as one of a deleted file, or of a file that is back; null when nothing changes. */
internal fun DriveUploadJob.withDeletedMissing(deleted: Boolean): DriveUploadJob? {
    if (state != DriveJobState.CLOUD_MISSING || kind != DriveUploadJob.KIND_MEDIA) return null
    return when {
        // One the user took off the queue keeps its reason: an undo must not bring it back.
        deleted -> if (queueHidden) null else copy(reason = DriveUploadJob.DELETED_MISSING, queueHidden = true)
        reason == DriveUploadJob.DELETED_MISSING -> copy(reason = "cloud_missing", queueHidden = false)
        else -> null
    }
}

/**
 * Facts about one locally known media file, resolved from the native history
 * (transfer.db). Used by the Drive -> local half of the baseline: a Drive file
 * whose local record was lost is re-registered as done with these values.
 */
data class LocalMediaFacts(
    val mediaId: String,
    val size: Long,
    val md5: String?,
    val fileName: String,
    val mimeType: String,
    val downloadedAt: Long,
)

/**
 * Outcome of one local-catalog lookup (build 111). [facts] is null when the
 * file could not be matched; [postKnown] then separates `no_post` (the whole
 * post is unknown) from `no_item` (the post exists, this item/role does not).
 */
data class LocalMediaLookup(
    val facts: LocalMediaFacts? = null,
    val postKnown: Boolean = false,
)

/**
 * Thin sink the reconciler drives when it flips a job's state. Implemented by
 * [DriveUploadScheduler] in production; a fake in unit tests.
 */
interface ReconcileJobSink {
    fun markJobState(
        assetId: String,
        state: DriveJobState,
        reason: String? = null,
        driveFileId: String? = null,
        /** build 111: cloud_missing / re-queue also drops the stale resumable session. */
        sessionUri: String? = null,
    ): DriveUploadJob?

    fun kick()

    /**
     * Registers a Drive-only file as a locally done job (baseline adoption).
     * Returns true when the job was actually written. Hidden from the queue
     * page like any "清除已完成" record, so badges see it as backed up again.
     */
    fun registerAdopted(job: DriveUploadJob): Boolean = false

    /** Ends the comparison of a record that came back from Drive: backed up, or [reason] it differs. */
    fun settleCheck(checked: DriveUploadJob, reason: String?) = Unit

    /**
     * Ends the comparison of an old backup ([DriveUploadJob.needsCheck]). The
     * same content only clears the mark; other content is marked and nothing else.
     */
    fun settleLegacy(checked: DriveUploadJob, reason: String?) = Unit

    /** Marks a finished job as different from Drive (see [DriveUploadJob.DIFFERS]). Never queues it. */
    fun markDiffers(assetId: String, reason: String, remote: DriveApiClient.DriveRemoteMedia): DriveUploadJob? =
        markJobState(assetId, DriveJobState.SKIPPED, reason, remote.fileId)

    /**
     * A missing file is on Drive again: backed up, or [reason] it does not count
     * as such. Never queues it. [deleted] ones stay out of the queue. A sink that
     * does not know [DriveUploadJob.UNVERIFIED] only takes over the state.
     */
    fun markRestored(
        assetId: String,
        remote: DriveApiClient.DriveRemoteMedia,
        reason: String?,
        deleted: Boolean,
    ): DriveUploadJob? = if (reason == null || reason == DriveUploadJob.UNVERIFIED) {
        markJobState(assetId, DriveJobState.DONE, "restored", remote.fileId)
    } else {
        markDiffers(assetId, reason, remote)
    }

    /** Hides missing backups of deleted files, or shows them again. Returns how many changed. */
    fun setDeletedMissing(assetIds: Collection<String>, deleted: Boolean): Int = 0
}

/**
 * Minimal persistence surface used for the throttle timestamp and the Drive
 * Changes page token. Adapter over [SharedPreferences] in production; a simple
 * in-memory map in unit tests.
 */
interface ReconcilePrefs {
    fun getString(key: String): String?
    fun getLong(key: String, defValue: Long): Long
    fun putString(key: String, value: String?)
    fun putLong(key: String, value: Long)
}

class SharedPreferencesReconcilePrefs(
    private val prefs: SharedPreferences,
) : ReconcilePrefs {
    override fun getString(key: String): String? = prefs.getString(key, null)
    override fun getLong(key: String, defValue: Long): Long = prefs.getLong(key, defValue)
    override fun putString(key: String, value: String?) {
        prefs.edit().putString(key, value).apply()
    }

    override fun putLong(key: String, value: Long) {
        prefs.edit().putLong(key, value).apply()
    }
}

/**
 * P1-4 cloud/Drive reconciliation (Drive Changes API).
 *
 * Principles (see docs/tasks/v2.0-design.md 云备份章节):
 * - The post exists iff the local catalog (history_db) says so; the Drive JSON
 *   is only its cloud copy. Drive operations only change a file's *cloud*
 *   state, never delete a post.
 * - Each file has two independent states: local (present / released / absent)
 *   and cloud (backed up / missing / not backed up).
 * - A file whose Drive copy has other content is marked as different and never
 *   uploaded (build 199): that could only replace the cloud copy.
 * - A file that is DELETED / TRASHED on Drive becomes
 *   missing (keep assetId, clear driveFileId). Auto-backup re-queues it only
 *   when the local file is still present; otherwise it is only marked so the
 *   UI shows "云端缺失" and offers "重新备份".
 *
 * build 110 fixes:
 * - The full baseline is now two-way. Drive -> local: a media file that the
 *   Drive listing returns but drive_upload.db has no `done` record for is
 *   re-registered from history (assetId -> mediaId/size/md5) instead of being
 *   re-uploaded. Files with no history row at all are only counted.
 * - Incremental changes honour `removed` (emptied trash sends no `file`), and
 *   a trashed file that is restored flips back to done.
 * - The first pass after an upgrade always runs a full baseline (epoch bump),
 *   ignoring the normal throttle, and then re-queues the posts JSON backfill.
 *
 * Runs on the native side next to [DriveUploadScheduler] and obeys the same
 * network policy.
 */
class DriveChangesReconciler(
    private val api: DriveApiClient,
    private val tokenProvider: DriveTokenProvider,
    private val jobStore: DriveJobStore,
    private val scheduler: ReconcileJobSink,
    private val mediaResolver: (mediaId: String) -> ResolvedDriveSource?,
    private val prefs: ReconcilePrefs,
    private val autoBackup: () -> Boolean,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    /**
     * Native history lookup for the Drive -> local direction. build 111: this
     * resolves against the Flutter history catalog (easysave_history.db, the
     * source of truth for every post ever downloaded) with transfer.db as a
     * fallback. Returns null [LocalMediaLookup.facts] when the file is not
     * matched (counted as `orphan`, split by [LocalMediaLookup.postKnown]).
     */
    private val localFacts: ((platform: String, postId: String, itemIndex: Int, role: String) -> LocalMediaLookup)? = null,
    /** Queues the native post JSON task for the given `platform to postId` pairs. */
    private val postJsonEnqueue: ((List<Pair<String, String>>, String) -> Int)? = null,
    /** v1.15 P2-1: keeps drive_post_cache / drive_remote_media_cache coherent when changes.list consumes the shared cursor. */
    private val catalogCache: DriveCatalogCacheStore? = null,
    /** Returns true when the job's item or post was already deleted locally. */
    private val isLocalDeleted: ((DriveUploadJob) -> Boolean)? = null,
) {
    companion object {
        const val PREF_START_PAGE_TOKEN = "drive_reconcile_start_page_token"
        const val PREF_LAST_MS = "drive_reconcile_last_ms"
        const val PREF_EPOCH = "drive_reconcile_epoch"
        const val MIN_INTERVAL_MS = 60_000L

        /**
         * Bump when reconciliation semantics change so the first pass after an
         * upgrade runs one full baseline regardless of the normal throttle.
         * 2 = build 110 (two-way baseline + `removed` handling).
         * 3 = build 111 (history_db-first matching + orphan reason split).
         * 4 = build 220 (restored files, missing backups of deleted posts).
         * 5 = build 222 (changes that the restore page had read first).
         */
        const val RECONCILE_EPOCH = 5L

        private val DONE_STATES = setOf(DriveJobState.DONE, DriveJobState.SKIPPED)

        /**
         * Shared reconciliation handling for jobs whose Drive file was deleted or trashed.
         * Returns a map of `assetId -> "requeued" | "marked"`.
         */
        fun handleMissingJobs(
            missing: List<DriveUploadJob>,
            scheduler: ReconcileJobSink,
            mediaResolver: (String) -> ResolvedDriveSource?,
            autoBackup: () -> Boolean,
            isLocalDeleted: ((DriveUploadJob) -> Boolean)? = null,
        ): Map<String, String> {
            val actions = linkedMapOf<String, String>()
            var requeued = 0
            val deleted = mutableListOf<String>()
            val auto = autoBackup()
            for (job in missing) {
                if (job.localDeletedAt != null || isLocalDeleted?.invoke(job) == true) {
                    if (job.state != DriveJobState.CLOUD_MISSING) {
                        scheduler.markJobState(
                            job.assetId,
                            DriveJobState.CLOUD_MISSING,
                            reason = DriveUploadJob.DELETED_MISSING,
                            driveFileId = null,
                        )
                    }
                    deleted.add(job.assetId)
                    actions[job.assetId] = "marked"
                    continue
                }
                val localPresent = try {
                    mediaResolver(job.mediaId) != null
                } catch (_: Throwable) {
                    false
                }
                if (job.state == DriveJobState.CLOUD_MISSING && !auto) continue
                if (auto && localPresent) {
                    // 本机有 + 云端缺失 + 自动备份 -> 自动补传（排在媒体文件之后）
                    val queued = scheduler.markJobState(
                        job.assetId,
                        DriveJobState.QUEUED,
                        reason = null,
                        driveFileId = null,
                    )
                    if (queued?.state == DriveJobState.QUEUED) {
                        requeued++
                        actions[job.assetId] = "requeued"
                    }
                } else {
                    // 只标记：保留 assetId，清空 driveFileId（本机不在时也仅标记）
                    scheduler.markJobState(
                        job.assetId,
                        DriveJobState.CLOUD_MISSING,
                        reason = "cloud_missing",
                        driveFileId = null,
                    )
                    actions[job.assetId] = "marked"
                }
            }
            hideDeleted(deleted, scheduler)
            if (requeued > 0) scheduler.kick()
            return actions
        }

        private fun hideDeleted(assetIds: Collection<String>, scheduler: ReconcileJobSink): Int {
            if (assetIds.isEmpty()) return 0
            val hidden = scheduler.setDeletedMissing(assetIds, true)
            if (hidden > 0) DriveLog.missingHidden(hidden)
            return hidden
        }
    }

    /**
     * Runs one reconciliation pass. [force] bypasses the one-minute throttle
     * (manual "立即检查" on the cloud-backup page). An upgrade always forces a
     * full baseline once.
     */
    suspend fun reconcile(force: Boolean = false): ReconcileResult {
        val start = nowMs()
        val last = prefs.getLong(PREF_LAST_MS, 0L)
        val token = prefs.getString(PREF_START_PAGE_TOKEN)
        // An upgrade must run one full baseline even inside the throttle window.
        // A never-reconciled install (no timestamp) is not an upgrade: its first
        // pass is a baseline anyway, and a stale token there should still take
        // the changes.list -> 410 -> baseline path.
        val upgradeBaseline = last > 0L && prefs.getLong(PREF_EPOCH, 0L) < RECONCILE_EPOCH
        if (!force && !upgradeBaseline && last > 0L && start - last < MIN_INTERVAL_MS) {
            return ReconcileResult(mode = "skipped", checked = 0, missing = 0, requeued = 0)
        }
        // The marker is about to move on. A catalog of an older version, which had
        // no marker of its own, still has to read what changed since this one.
        if (!token.isNullOrBlank() && prefs.getString(DriveCatalogSyncer.PREF_PAGE_TOKEN) == null &&
            prefs.getLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 0L) == 1L
        ) {
            prefs.putString(DriveCatalogSyncer.PREF_PAGE_TOKEN, token)
        }
        val result = if (upgradeBaseline || token.isNullOrBlank()) {
            runBaseline(start)
        } else {
            try {
                runChanges(token, start)
            } catch (_: DriveApiException) {
                // Invalid / expired page token -> re-establish a full baseline.
                runBaseline(start)
            }
        }
        if (result.mode == "baseline") {
            prefs.putLong(PREF_EPOCH, RECONCILE_EPOCH)
        }
        prefs.putLong(PREF_LAST_MS, nowMs())
        return result
    }

    private suspend fun runBaseline(start: Long): ReconcileResult {
        DriveLog.event("[DRIVE] full_reconcile start")
        // Before the listing: what changes meanwhile is then read by the next check.
        val newToken = api.getStartPageToken(tokenProvider)
        val remote = api.listMediaFilesBaseline(tokenProvider)
        val media = remote.filter { it.kind == DriveUploadJob.KIND_MEDIA && !it.trashed }
        val remoteByKey = media.associateBy { it.assetId }
        val copiesByKey = media.groupBy { it.assetId }
        var differing = 0
        val jobs = jobStore.getAllJobs()
        val byAsset = jobs.associateBy { it.assetId }

        // ---- Drive -> local: adopt files whose local done record was lost ----
        var adopted = 0
        var orphanNoPost = 0
        var orphanNoItem = 0
        var orphanBadAssetId = 0
        for (file in media) {
            if (byAsset.containsKey(file.assetId)) continue
            val lookup = resolveFacts(file)
            val facts = lookup?.facts
            if (facts == null) {
                // build 111: every orphan also records why — no record for the
                // post, a known post without this item, or an unusable assetId.
                if (lookup == null) {
                    orphanBadAssetId++
                } else if (!lookup.postKnown) {
                    orphanNoPost++
                } else {
                    orphanNoItem++
                }
                continue
            }
            val job = compared(DriveUploadJob(
                    assetId = file.assetId,
                    mediaId = facts.mediaId,
                    platform = file.props["platform"].orEmpty().ifBlank { platformOf(file.assetId) },
                    postId = file.props["postId"].orEmpty().ifBlank { postIdOf(file.assetId) },
                    itemIndex = file.props["itemIndex"]?.toIntOrNull() ?: 1,
                    role = file.props["role"].orEmpty().ifBlank { "main" },
                    fileName = facts.fileName,
                    mimeType = facts.mimeType,
                    downloadedAt = facts.downloadedAt,
                    expectedSize = if (file.size > 0) file.size else facts.size,
                    state = DriveJobState.DONE,
                    reason = "adopted",
                    driveFileId = file.fileId,
                    queueHidden = true,
                    kind = DriveUploadJob.KIND_MEDIA,
                    md5 = file.md5Checksum ?: facts.md5,
            ), copiesByKey.getValue(file.assetId))
            if (!scheduler.registerAdopted(job)) continue
            adopted++
            if (job.differs) differing++
        }

        // ---- local -> Drive: unchanged behaviour (mark or re-upload) ----
        val tracked = jobs.filter { it.kind == DriveUploadJob.KIND_MEDIA && it.state in DONE_STATES }
        val missing = tracked.filter { job ->
            val r = remoteByKey[job.assetId]
            // A file of another size is still there. Uploading again could only replace it.
            r == null || r.trashed
        }
        val requeued = processMissing(missing)
        for (job in tracked) {
            if (job.state != DriveJobState.DONE) continue
            if (markIfDifferent(job, copiesByKey[job.assetId] ?: continue)) differing++
        }

        // A cloud-missing file that is back in the Drive listing (restored from
        // the trash) counts as backed up again.
        var restored = 0
        var restoredDiffering = 0
        for (job in jobs.filter { it.kind == DriveUploadJob.KIND_MEDIA && it.state == DriveJobState.CLOUD_MISSING }) {
            val back = restore(job, copiesByKey[job.assetId] ?: continue) ?: continue
            restored++
            if (back.differs) {
                differing++
                restoredDiffering++
            }
        }
        logRestored("baseline", restored, restoredDiffering)
        // Missing backups of posts that were deleted before or after the loss.
        val leftOver = jobStore.getAllJobs().filter {
            it.kind == DriveUploadJob.KIND_MEDIA && it.state == DriveJobState.CLOUD_MISSING
        }
        val hiddenBefore = jobs.filter { it.queueHidden }.mapTo(HashSet()) { it.assetId }
        hideDeleted(leftOver.filter { !it.queueHidden && isDeleted(it) }.map { it.assetId }, scheduler)
        // An older version kept the mark after an undo.
        val back = leftOver.filter { it.reason == DriveUploadJob.DELETED_MISSING && !isDeleted(it) }
        if (back.isNotEmpty()) scheduler.setDeletedMissing(back.map { it.assetId }, false)
        val hidden = leftOver.count { it.assetId !in hiddenBefore && jobStore.getJob(it.assetId)?.queueHidden == true }

        if (!newToken.isNullOrBlank()) {
            prefs.putString(PREF_START_PAGE_TOKEN, newToken)
        }
        if (catalogCache != null && prefs.getLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 0L) == 1L) {
            val now = nowMs()
            catalogCache.replaceAllRemoteMediaCaches(
                media.map { rf ->
                    DriveCachedRemoteMedia(
                        driveFileId = rf.fileId,
                        assetId = rf.assetId,
                        size = rf.size,
                        md5 = rf.md5Checksum,
                        modifiedTime = rf.modifiedTime,
                        trashed = false,
                        platform = rf.props["platform"].orEmpty().ifBlank { platformOf(rf.assetId) },
                        postId = rf.props["postId"].orEmpty().ifBlank { postIdOf(rf.assetId) },
                        itemIndex = rf.props["itemIndex"]?.toIntOrNull() ?: 1,
                        role = rf.props["role"].orEmpty().ifBlank { "main" },
                        updatedAt = now,
                    )
                },
            )
        }
        val ms = nowMs() - start
        DriveLog.reconcileBaseline(
            localChecked = tracked.size,
            driveListed = media.size,
            adopted = adopted,
            orphan = orphanNoPost + orphanNoItem + orphanBadAssetId,
            missing = missing.size,
            requeued = requeued,
            ms = ms,
            orphanNoPost = orphanNoPost,
            orphanNoItem = orphanNoItem,
            orphanBadAssetId = orphanBadAssetId,
        )
        if (differing > 0) DriveLog.d("[DRIVE] reconcile_differs mode=baseline count=$differing")
        val checked = jobs.count { it.kind == DriveUploadJob.KIND_MEDIA }
        DriveLog.event("[DRIVE] full_reconcile done checked=$checked restored=$restored hidden=$hidden ms=$ms")
        // Every baseline re-runs the posts JSON backfill (idempotent: post jobs
        // de-duplicate by postKey and are the lowest priority in the queue).
        enqueuePostJsonForBackedUpPosts("backfill")
        return ReconcileResult(
            mode = "baseline",
            checked = tracked.size,
            missing = missing.size,
            requeued = requeued,
            driveListed = media.size,
            adopted = adopted,
            orphan = orphanNoPost + orphanNoItem + orphanBadAssetId,
            orphanNoPost = orphanNoPost,
            orphanNoItem = orphanNoItem,
            orphanBadAssetId = orphanBadAssetId,
            differing = differing,
        )
    }

    private suspend fun runChanges(pageToken: String, start: Long): ReconcileResult {
        val page = api.listChanges(pageToken, tokenProvider)
        val jobs = jobStore.getAllJobs().filter { it.kind == DriveUploadJob.KIND_MEDIA }
        val byAsset = jobs.associateBy { it.assetId }
        // A permanently deleted file arrives as `{fileId, removed:true}` with no
        // `file` object, so the only way back to the job is the stored Drive id.
        val byFileId = jobs.filter { !it.driveFileId.isNullOrBlank() }
            .associateBy { it.driveFileId!! }
        val toMissing = mutableListOf<DriveUploadJob>()
        var differing = 0
        var restored = 0
        var restoredDiffering = 0
        val affectedPosts = LinkedHashSet<Pair<String, String>>()

        val cache = if (catalogCache != null &&
            prefs.getLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 0L) == 1L
        ) {
            catalogCache
        } else {
            null
        }
        val now = nowMs()

        // Only the last state of a file counts. An earlier one, such as the trash
        // it was restored from, must not queue anything.
        val latest = page.changes.associateBy { it.fileId }
        for (change in latest.values) {
            if (change.file?.kind == "thumb") continue
            if (cache != null) {
                val rf = change.file
                val isPost = rf?.kind == DriveUploadJob.KIND_POST ||
                    (rf == null && cache.getPostCache(change.fileId) != null)
                val isMedia = rf?.kind == DriveUploadJob.KIND_MEDIA ||
                    (rf == null && cache.getRemoteMediaCache(change.fileId) != null)
                if (change.removed || change.trashed) {
                    if (isPost) cache.deletePostCache(change.fileId)
                    if (isMedia) {
                        if (change.removed) {
                            cache.deleteRemoteMediaCache(change.fileId)
                        } else {
                            cache.markRemoteMediaTrashed(change.fileId, trashed = true)
                        }
                    }
                } else if (rf != null) {
                    if (isPost) {
                        cache.markPostCacheNeedsRefetch(
                            driveFileId = rf.fileId,
                            postKey = rf.assetId,
                            modifiedTime = rf.modifiedTime,
                            md5Checksum = rf.md5Checksum,
                        )
                    } else if (isMedia) {
                        cache.upsertRemoteMediaCache(
                            DriveCachedRemoteMedia(
                                driveFileId = rf.fileId,
                                assetId = rf.assetId,
                                size = rf.size,
                                md5 = rf.md5Checksum,
                                modifiedTime = rf.modifiedTime,
                                trashed = false,
                                platform = rf.props["platform"].orEmpty().ifBlank { platformOf(rf.assetId) },
                                postId = rf.props["postId"].orEmpty().ifBlank { postIdOf(rf.assetId) },
                                itemIndex = rf.props["itemIndex"]?.toIntOrNull() ?: 1,
                                role = rf.props["role"].orEmpty().ifBlank { "main" },
                                updatedAt = now,
                            ),
                        )
                    }
                }
            }
            // Post JSON files only matter for the post task queue, never for badges.
            val job = change.assetId?.let { byAsset[it] } ?: byFileId[change.fileId]
            if (job == null) {
                DriveLog.change(change.logKey, change.removed, change.trashed, false, "ignored")
                continue
            }
            val nowMissing = change.removed || change.trashed
            if (nowMissing && isReplacedCopy(change, job, latest)) {
                DriveLog.change(job.assetId, change.removed, change.trashed, true, "other_copy")
                continue
            }
            if (nowMissing) {
                if (job.state in DONE_STATES) {
                    toMissing.add(job)
                    affectedPosts.add(job.platform to job.postId)
                }
                // Already cloud-missing: nothing to flip, but it is known.
                DriveLog.change(job.assetId, change.removed, change.trashed, true, "missing")
                continue
            }
            // Present again (restored from the trash, or re-uploaded elsewhere).
            if (job.state == DriveJobState.CLOUD_MISSING && change.file != null) {
                val back = restore(job, listOf(change.file))
                if (back?.differs == true) {
                    differing++
                    restoredDiffering++
                }
                if (back != null) {
                    restored++
                    affectedPosts.add(job.platform to job.postId)
                }
                DriveLog.change(job.assetId, change.removed, change.trashed, true, if (back?.differs == true) "differs" else "ok")
                continue
            }
            // Another copy of the asset may change; the job is about its own file.
            if (change.file != null &&
                job.state == DriveJobState.DONE && job.driveFileId == change.file.fileId &&
                markIfDifferent(job, listOf(change.file))
            ) {
                differing++
                affectedPosts.add(job.platform to job.postId)
                DriveLog.change(job.assetId, change.removed, change.trashed, true, "differs")
                continue
            }
            DriveLog.change(job.assetId, change.removed, change.trashed, true, "ok")
        }

        logRestored("changes", restored, restoredDiffering)
        val requeued = processMissing(toMissing)
        if (affectedPosts.isNotEmpty()) {
            // Its files, not the post: what is on Drive decides which ones are listed.
            postJsonEnqueue?.invoke(affectedPosts.toList(), "cloud_state_changed")
        }

        val newToken = page.newStartPageToken
        if (!newToken.isNullOrBlank()) {
            prefs.putString(PREF_START_PAGE_TOKEN, newToken)
        }
        val ms = nowMs() - start
        DriveLog.reconcile("changes", jobs.size, toMissing.size, requeued, ms)
        if (differing > 0) DriveLog.d("[DRIVE] reconcile_differs mode=changes count=$differing")
        return ReconcileResult(
            mode = "changes",
            checked = jobs.size,
            missing = toMissing.size,
            requeued = requeued,
            driveListed = page.changes.size,
            differing = differing,
        )
    }

    /**
     * The asset was deleted and saved again: [change] is about its former file,
     * which says nothing about the file [job] names. That one has its own change.
     */
    private fun isReplacedCopy(
        change: DriveApiClient.DriveChange,
        job: DriveUploadJob,
        latest: Map<String, DriveApiClient.DriveChange>,
    ): Boolean {
        val own = job.driveFileId?.takeIf { it.isNotBlank() && it != change.fileId } ?: return false
        return own in latest || jobStore.getJob("delete:${job.assetId}") != null
    }

    /** What a record that came back from Drive counts as until the file on the phone was read. */
    private fun compared(job: DriveUploadJob, copies: List<DriveApiClient.DriveRemoteMedia>): DriveUploadJob {
        val local = resolveLocal(job) ?: return job
        val same = copies.firstOrNull { it.size == local.size } ?: copies.maxBy { it.size }
        return job.copy(
            driveFileId = same.fileId,
            expectedSize = if (same.size > 0) same.size else job.expectedSize,
            md5 = same.md5Checksum ?: job.md5,
        ).comparedBySize(local.size)
    }

    private fun resolveLocal(job: DriveUploadJob): ResolvedDriveSource? = try {
        mediaResolver(job.mediaId)
    } catch (_: Exception) {
        null
    }

    private fun isDeleted(job: DriveUploadJob): Boolean =
        job.localDeletedAt != null || isLocalDeleted?.invoke(job) == true

    /**
     * Ends the missing state of [job]: its Drive [copies] are there again. They
     * count as its backup only when their content is known to be the same.
     */
    private suspend fun restore(job: DriveUploadJob, copies: List<DriveApiClient.DriveRemoteMedia>): DriveUploadJob? {
        val local = resolveLocal(job)?.takeIf(::readable)
        val same = copies.firstOrNull {
            !job.md5.isNullOrBlank() && it.md5Checksum.equals(job.md5, ignoreCase = true)
        } ?: local?.let { sameCopy(it, copies) }
        val reason = when {
            same != null -> null
            local == null && (job.md5.isNullOrBlank() || copies.all { it.md5Checksum.isNullOrBlank() }) ->
                DriveUploadJob.UNVERIFIED
            else -> differenceOf(local?.size ?: job.expectedSize, copies)
        }
        val back = scheduler.markRestored(
            job.assetId, same ?: copies.maxBy { it.size }, reason, isDeleted(job),
        ) ?: return null
        DriveLog.d("[DRIVE] restored asset=${DriveLog.shortHash(job.assetId)} result=${if (reason == null) "ok" else "differs"}")
        return back
    }

    private fun logRestored(mode: String, count: Int, differing: Int) {
        if (count > 0) DriveLog.event("[DRIVE] restored_total mode=$mode ok=${count - differing} differs=$differing")
    }

    private fun readable(local: ResolvedDriveSource): Boolean = try {
        local.source.openInputStream(0L).close()
        true
    } catch (_: Exception) {
        false
    }

    /** The one of [copies] with the content of the file on the phone. */
    private suspend fun sameCopy(
        local: ResolvedDriveSource,
        copies: List<DriveApiClient.DriveRemoteMedia>,
    ): DriveApiClient.DriveRemoteMedia? = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        val sameSize = copies.filter { it.size == local.size }
        val md5 = if (sameSize.isEmpty()) null else try {
            driveSourceMd5(local.source)
        } catch (_: java.io.IOException) {
            null
        }
        sameSize.firstOrNull { it.md5Checksum.isNullOrBlank() || it.md5Checksum.equals(md5, ignoreCase = true) }
            ?: copies.firstOrNull { sameAsBackup(local.source, local.size, it.md5Checksum, it.size, jobStore) }
    }

    private fun differenceOf(size: Long, copies: List<DriveApiClient.DriveRemoteMedia>): String = when {
        copies.any { it.size == size } -> DriveUploadJob.LOCAL_MD5
        size < copies.maxOf { it.size } -> DriveUploadJob.LOCAL_SMALLER
        else -> DriveUploadJob.LOCAL_LARGER
    }

    /**
     * Marks [job] when none of the Drive [copies] is the backed-up content.
     * A record that disagrees is checked against the local file first: records
     * of older versions may have a size that was never updated.
     */
    private suspend fun markIfDifferent(job: DriveUploadJob, copies: List<DriveApiClient.DriveRemoteMedia>): Boolean {
        if (isDeleted(job)) return false
        val asRecorded = copies.any {
            if (!it.md5Checksum.isNullOrBlank() && !job.md5.isNullOrBlank()) {
                it.md5Checksum.equals(job.md5, ignoreCase = true)
            } else {
                it.size <= 0 || job.expectedSize <= 0 || it.size == job.expectedSize
            }
        }
        if (asRecorded) return false
        val local = resolveLocal(job)
        val size = local?.size ?: job.expectedSize
        if (size <= 0) return false
        if (local != null && sameCopy(local, copies) != null) return false
        return scheduler.markDiffers(job.assetId, differenceOf(size, copies), copies.maxBy { it.size }) != null
    }

    /**
     * Resolves the local facts for one Drive file, or null when the asset is
     * too broken to even ask (no platform/postId in props or assetId) — that
     * case is counted as `bad_asset_id`.
     */
    private fun resolveFacts(file: DriveApiClient.DriveRemoteMedia): LocalMediaLookup? {
        val resolver = localFacts ?: return null
        val platform = file.props["platform"].orEmpty().ifBlank { platformOf(file.assetId) }
        val postId = file.props["postId"].orEmpty().ifBlank { postIdOf(file.assetId) }
        val itemIndex = file.props["itemIndex"]?.toIntOrNull() ?: 1
        val role = file.props["role"].orEmpty().ifBlank { "main" }
        if (platform.isBlank() || postId.isBlank()) return null
        return try {
            resolver(platform.trim().lowercase(), postId.trim(), itemIndex, role)
        } catch (_: Throwable) {
            null
        }
    }

    /** Queues the native post JSON task for every post that has at least one backed-up file. */
    private fun enqueuePostJsonForBackedUpPosts(reason: String) {
        val enqueue = postJsonEnqueue ?: return
        val posts = jobStore.getAllJobs()
            .filter { it.kind == DriveUploadJob.KIND_MEDIA && it.inCloud }
            .map { it.platform to it.postId }
            .distinct()
        if (posts.isEmpty()) return
        try {
            enqueue(posts, reason)
        } catch (_: Throwable) {
        }
    }

    private fun processMissing(missing: List<DriveUploadJob>): Int {
        val actions = handleMissingJobs(
            missing = missing,
            scheduler = scheduler,
            mediaResolver = mediaResolver,
            autoBackup = autoBackup,
            isLocalDeleted = isLocalDeleted,
        )
        return actions.values.count { it == "requeued" }
    }

    private fun platformOf(assetId: String): String = assetId.substringBefore(':', "")

    private fun postIdOf(assetId: String): String {
        val afterPlatform = assetId.substringAfter(':', "")
        return afterPlatform.substringBefore('#', "")
    }
}
