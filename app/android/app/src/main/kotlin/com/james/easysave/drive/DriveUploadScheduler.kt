package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.SSLException

data class ResolvedDriveSource(
    val source: DriveUploadSource,
    val size: Long,
    val mimeType: String,
    val fileName: String,
    /** When the file was last changed; with the size it tells whether a stored MD5 still holds. */
    val modifiedAt: Long? = null,
)

data class DriveNotificationSummary(
    val activeCount: Int,
    val doneCount: Int,
    val totalCount: Int,
    val totalBytes: Long = 0L,
    val uploadedBytes: Long = 0L,
    val pausedReason: String? = null,
    val isIdle: Boolean = activeCount == 0,
    val failedCount: Int = 0,
    /** Whether the default network is currently NET_CAPABILITY_VALIDATED. */
    val networkValidated: Boolean = true,
    /** Jobs currently UPLOADING or VERIFYING (bytes are moving). */
    val runningCount: Int = 0,
    /** Current Wi-Fi-only policy. */
    val wifiOnly: Boolean = true,
    /** Whether the current network is unmetered (validated && !metered). */
    val unmetered: Boolean = true,
)

sealed interface DriveSchedulerEvent {
    data class Enqueue(val jobs: List<DriveUploadJob>) : DriveSchedulerEvent
    data class Cancel(val assetId: String) : DriveSchedulerEvent
    data object CancelAllQueued : DriveSchedulerEvent
    data object RemoveAllFailed : DriveSchedulerEvent
    data class Retry(val assetId: String) : DriveSchedulerEvent
    data object RetryAllFailed : DriveSchedulerEvent
    data object ClearCompleted : DriveSchedulerEvent
    data object ClearAll : DriveSchedulerEvent
    data class SetWifiOnly(val enabled: Boolean) : DriveSchedulerEvent
    data class PauseQueue(val reason: String) : DriveSchedulerEvent
    data object ResumeQueue : DriveSchedulerEvent
    data object Restore : DriveSchedulerEvent
    data class NetworkChanged(val isAvailable: Boolean) : DriveSchedulerEvent
    data class WorkerFinished(
        val assetId: String,
        val state: DriveJobState,
        val reason: String? = null,
        val driveFileId: String? = null,
        val uploadedBytes: Long = 0L,
        val pauseQueueReason: String? = null,
        val md5: String? = null,
        val uploadSuccessAccount: String? = null,
        val uploadSuccessAt: Long? = null,
        /** Size of the Drive file a skipped job differs from. */
        val cloudSize: Long? = null,
    ) : DriveSchedulerEvent
    /** The post is being saved again: its deletes that have not run must not run any more. */
    data class CancelDeletes(val platform: String, val postId: String) : DriveSchedulerEvent
    /** Asks Drive again about the files that wait for it. */
    data object ConfirmCopies : DriveSchedulerEvent
    /** Drive was asked for [fileIds] (by asset); [states] is keyed by file. */
    data class CopiesChecked(val fileIds: Map<String, String>, val states: Map<String, String>) : DriveSchedulerEvent
    /** Looks at the queue again: a held post file may be free to go. */
    data object Wake : DriveSchedulerEvent
    data class Sync(val ack: CompletableDeferred<Unit>) : DriveSchedulerEvent
}

data class DriveUploadProgressEvent(
    val type: String, // job_state | job_progress | queue_paused | queue_cleared
    val assetId: String,
    val state: DriveJobState,
    val uploadedBytes: Long,
    val totalBytes: Long,
    val reason: String? = null,
    val driveFileId: String? = null,
    val pausedReason: String? = null,
    /** When this event left the native side, for the badge latency log. */
    val nativeMs: Long = System.currentTimeMillis(),
    /** `media`, `post` (the posts JSON task) or `delete` (moves a Drive file to the trash). */
    val kind: String = DriveUploadJob.KIND_MEDIA,
)

/**
 * Single-thread actor upload scheduler (concurrency = 1) running inside TransferService.
 * Persists queue state & resumable session URIs in drive_upload.db (drive_upload_jobs).
 */
class DriveUploadScheduler(
    private val jobStore: DriveJobStore,
    private val folderCache: DriveFolderCache,
    private val apiClient: DriveApiClient,
    private val tokenProvider: DriveTokenProvider,
    private val mediaResolver: (mediaId: String) -> ResolvedDriveSource?,
    private val networkChecker: NetworkCapabilityChecker,
    private val scope: CoroutineScope,
    private val eventListener: (DriveUploadProgressEvent) -> Unit = {},
    private val onIdleChanged: ((Boolean) -> Unit)? = null,
    private val backoffSeconds: List<Long> = DriveApiClient.DEFAULT_BACKOFF_SECONDS,
    initialWifiOnly: Boolean = true,
    private val networkEvalDelayMs: Long = 2_000L,
    private val networkGraceWindowMs: Long = 15_000L,
    private val networkGraceRetryDelayMs: Long = 5_000L,
    /**
     * Builds the `posts/<platform>_<postId>.json` body from local data only
     * (drive_upload.db + transfer.db + acked post metadata), so the post task
     * never needs a Flutter engine. Null disables the post task.
     */
    private val postJsonBuilder: ((platform: String, postId: String) -> String?)? = null,
    val postTags: DrivePostTags? = null,
    private val uploadAccountKey: () -> String? = { null },
    /**
     * Whether cloud thumbnails of a post are still to be uploaded. Its JSON
     * lists them, so it waits for the last one instead of being written again
     * after each. Null: it never waits.
     */
    private val thumbsPending: ((platform: String, postId: String) -> Boolean)? = null,
    /** How long the JSON waits without a new thumbnail once nothing else is queued. */
    private val postHoldMs: Long = 120_000L,
    /** First pause before Drive is asked again about a copy it did not answer for. */
    private val confirmRetryMs: Long = 60_000L,
) : ReconcileJobSink {
    companion object {
        val ALLOWED_PLATFORMS = setOf("xhs", "instagram", "x", "tiktok")

        fun isNetworkError(t: Throwable): Boolean {
            var cur: Throwable? = t
            while (cur != null) {
                if (cur is UnknownHostException ||
                    cur is ConnectException ||
                    cur is SocketTimeoutException ||
                    cur is SSLException
                ) {
                    return true
                }
                if (cur is IOException && cur !is DriveApiException) {
                    return true
                }
                cur = cur.cause
            }
            return false
        }
    }

    val jobs = ConcurrentHashMap<String, DriveUploadJob>()
    private val actorChannel = Channel<DriveSchedulerEvent>(Channel.UNLIMITED)

    @Volatile
    var wifiOnly: Boolean = initialWifiOnly
        private set

    @Volatile
    var queuePausedReason: String? = null
        private set

    @Volatile
    var notificationSnapshot: DriveNotificationSummary = DriveNotificationSummary(0, 0, 0)
        private set

    @Volatile
    private var lastNetworkChangeAtMs: Long? = null

    private var activeAssetId: String? = null
    private var activeCoroutineJob: Job? = null
    private var networkWaiter: CompletableDeferred<Unit>? = null
    private var lastOrderTs: Long = 0L

    /**
     * Post JSON tasks waiting for thumbnails, with the time they go anyway
     * (0: not running yet). In memory only: after a restart they go at once.
     */
    private val heldPosts = ConcurrentHashMap<String, Long>()
    private val rewriteAfterUpload = ConcurrentHashMap.newKeySet<String>()

    /** Files whose Drive copy was deleted, by post, until its last delete ends. */
    private val removedByPost = HashMap<String, Int>()
    private var holdTimer: Job? = null

    /** Signals that only held post files are left, so their thumbnails can go now. */
    internal val holdSignal = Channel<Unit>(Channel.CONFLATED)

    // Actor only: one question at a time, and the pause before the next one.
    private var confirming = false
    private var confirmFailures = 0
    private var confirmTimer: Job? = null
    private val lastProgressEmitMs = ConcurrentHashMap<String, Long>()

    private fun nextOrderTs(): Long {
        val now = System.currentTimeMillis()
        lastOrderTs = if (now > lastOrderTs) now else lastOrderTs + 1L
        return lastOrderTs
    }

    init {
        scope.launch {
            for (event in actorChannel) {
                try {
                    processEvent(event)
                    publishNotificationSnapshot()
                } catch (_: Throwable) {
                } finally {
                    if (event is DriveSchedulerEvent.Sync) {
                        event.ack.complete(Unit)
                    }
                }
            }
        }
    }

    /** Suspends until all previously enqueued actor events and snapshot updates complete. */
    internal suspend fun awaitActorIdle() {
        val ack = CompletableDeferred<Unit>()
        send(DriveSchedulerEvent.Sync(ack))
        ack.await()
    }

    private fun publishNotificationSnapshot() {
        notificationSnapshot = computeNotificationSummary()
    }

    fun send(event: DriveSchedulerEvent) {
        actorChannel.trySend(event)
    }

    fun isIdle(): Boolean {
        if (activeAssetId != null) return false
        if (queuePausedReason != null) return true
        return jobs.values.none {
            it.state == DriveJobState.QUEUED ||
                it.state == DriveJobState.UPLOADING ||
                it.state == DriveJobState.VERIFYING ||
                it.state == DriveJobState.WAITING_NETWORK ||
                it.state == DriveJobState.WAITING_WIFI
        }
    }

    /** Unfinished tasks other than post files that wait for their thumbnails. */
    fun hasOtherWork(): Boolean = snapshot().any { !it.state.isTerminal && !isHeld(it.assetId) }

    fun isHeld(assetId: String): Boolean = heldPosts.containsKey(assetId)

    fun hasWaiting(): Boolean = jobs.values.any {
        it.state == DriveJobState.WAITING_WIFI || it.state == DriveJobState.WAITING_NETWORK
    }

    /** Something is uploading or about to. Tasks waiting for a network do not count. */
    fun isBusy(): Boolean = activeAssetId != null ||
        queuePausedReason == null && jobs.values.any { it.state == DriveJobState.QUEUED }

    private fun networkAllows(): Boolean = if (wifiOnly) {
        networkChecker.isDefaultNetworkUnmetered()
    } else {
        networkChecker.isDefaultNetworkValidated()
    }

    /**
     * Restarts tasks that wait for a network when the current one will do. For
     * callers other than the service's own network callback, which exists only
     * while the service runs. Returns whether there was anything to restart.
     */
    fun resumeWaiting(): Boolean {
        if (jobs.values.any { it.awaitsCopy }) send(DriveSchedulerEvent.ConfirmCopies)
        if (queuePausedReason != null || !hasWaiting() || !networkAllows()) return false
        send(DriveSchedulerEvent.NetworkChanged(true))
        return true
    }

    /** [known]: finished files of a post that was saved again. They are checked, not uploaded. */
    fun enqueue(rawJobs: List<DriveUploadJob>, known: Boolean = false): Int {
        val valid = mutableListOf<DriveUploadJob>()
        val byPost = LinkedHashMap<String, MutableList<String>>()
        var rejected = 0
        for (job in rawJobs) {
            if (job.platform !in ALLOWED_PLATFORMS) {
                DriveLog.enqueueRejected("no_platform")
                rejected++
                continue
            }
            valid.add(job)
            byPost.getOrPut(job.postId) { mutableListOf() }.add(job.role)
        }
        for ((postId, roles) in byPost) {
            if (known) {
                DriveLog.d("[DRIVE] resave_known post=${DriveLog.shortHash(postId)} files=${roles.size}")
            } else {
                DriveLog.enqueueSummary(postId, roles.size, roles.distinct(), rejected)
            }
        }
        if (valid.isNotEmpty()) {
            send(DriveSchedulerEvent.Enqueue(valid))
        }
        return valid.size
    }

    fun cancel(assetId: String) = send(DriveSchedulerEvent.Cancel(assetId))

    /** Called when a post is saved again. A delete that is already running finishes. */
    fun cancelDeletes(platform: String, postId: String) =
        send(DriveSchedulerEvent.CancelDeletes(platform.trim().lowercase(), postId.trim()))
    fun cancelAllQueued() = send(DriveSchedulerEvent.CancelAllQueued)
    fun removeAllFailed() = send(DriveSchedulerEvent.RemoveAllFailed)
    fun retry(assetId: String) = send(DriveSchedulerEvent.Retry(assetId))
    fun retryAllFailed() = send(DriveSchedulerEvent.RetryAllFailed)
    /// "清除已完成": hides done/skipped jobs (queue_hidden=1) in drive_upload.db
    /// without deleting them, so history badges keep seeing them as backed up.
    /// Synchronous so the Flutter caller sees the updated snapshot immediately.
    fun hideCompletedNow(): Int {
        val targets = jobs.values.filter { it.state == DriveJobState.DONE || it.state == DriveJobState.SKIPPED }
        var hidden = 0
        for (cur in targets) {
            if (!cur.queueHidden) {
                val next = cur.copy(queueHidden = true)
                jobs[next.assetId] = next
                jobStore.upsertJob(next)
                hidden++
            }
        }
        return hidden
    }
    fun clearCompleted() = send(DriveSchedulerEvent.ClearCompleted)
    fun clearAll() = send(DriveSchedulerEvent.ClearAll)
    fun setWifiOnly(enabled: Boolean) = send(DriveSchedulerEvent.SetWifiOnly(enabled))
    fun pauseQueue(reason: String) = send(DriveSchedulerEvent.PauseQueue(reason))
    fun resumeQueue() = send(DriveSchedulerEvent.ResumeQueue)
    fun restoreFromStore() = send(DriveSchedulerEvent.Restore)

    internal fun onRestoreBindingChanged(binding: DriveUploadJob) {
        jobs[binding.assetId] = binding
        emitState(binding)
    }

    /** P1-4 reconciliation: mark a job's state (e.g. DONE -> CLOUD_MISSING) and persist it. */
    override fun markJobState(
        assetId: String,
        state: DriveJobState,
        reason: String?,
        driveFileId: String?,
        sessionUri: String?,
    ): DriveUploadJob? {
        val cur = jobs[assetId] ?: jobStore.getJob(assetId) ?: return null
        return updateJobState(cur, state, reason = reason, driveFileId = driveFileId, sessionUri = sessionUri)
    }

    /** Not a queue transition: a finished backup turned out to have other content on Drive. */
    override fun markDiffers(assetId: String, reason: String, remote: DriveApiClient.DriveRemoteMedia): DriveUploadJob? {
        val cur = jobs[assetId] ?: jobStore.getJob(assetId) ?: return null
        // An upload that started meanwhile compares on its own.
        if (!cur.state.isTerminal) return null
        val next = cur.differing(reason, remote).copy(updatedAt = System.currentTimeMillis())
        DriveLog.jobTransition(assetId, cur.role, cur.state.value, next.state.value, reason)
        jobs[assetId] = next
        jobStore.upsertJob(next)
        emitState(next)
        return next
    }

    /** Not a queue transition either: only a record that is still missing comes back. */
    override fun markRestored(
        assetId: String,
        remote: DriveApiClient.DriveRemoteMedia,
        reason: String?,
        deleted: Boolean,
    ): DriveUploadJob? {
        val cur = jobs[assetId] ?: jobStore.getJob(assetId) ?: return null
        if (cur.state != DriveJobState.CLOUD_MISSING) return null
        val now = System.currentTimeMillis()
        val restored = if (reason == null) {
            val size = if (remote.size > 0) remote.size else cur.expectedSize
            cur.copy(
                state = DriveJobState.DONE,
                reason = "restored",
                driveFileId = remote.fileId,
                md5 = remote.md5Checksum ?: cur.md5,
                expectedSize = size,
                uploadedBytes = size,
                sessionUri = null,
            )
        } else {
            cur.differing(reason, remote)
        }
        val next = restored.copy(
            queueHidden = restored.queueHidden || deleted,
            updatedAt = now,
            completedAt = cur.completedAt ?: now,
        )
        DriveLog.jobTransition(assetId, cur.role, cur.state.value, next.state.value, next.reason)
        store(next)
        return next
    }

    override fun setDeletedMissing(assetIds: Collection<String>, deleted: Boolean): Int {
        val changed = assetIds.toSet().mapNotNull { id ->
            (jobs[id] ?: jobStore.getJob(id))?.withDeletedMissing(deleted)
        }
        changed.forEach(::store)
        return changed.size
    }

    /** The outcome for a job as [checked]; ignored when the job has changed since. */
    override fun settleCheck(checked: DriveUploadJob, reason: String?) {
        val cur = jobs[checked.assetId] ?: jobStore.getJob(checked.assetId) ?: return
        // A file marked as different can still turn out to be the same.
        val recognised = cur.differs && reason == null && cur.reason == checked.reason
        if (!cur.unchecked && !recognised || cur.awaitsCopy || cur.mediaId != checked.mediaId || cur.driveFileId != checked.driveFileId) return
        val next = cur.settled(reason).copy(updatedAt = System.currentTimeMillis())
        DriveLog.jobTransition(cur.assetId, cur.role, cur.state.value, next.state.value, next.reason)
        jobs[cur.assetId] = next
        jobStore.upsertJob(next)
        emitState(next)
    }

    override fun settleLegacy(checked: DriveUploadJob, reason: String?) {
        val cur = jobs[checked.assetId] ?: jobStore.getJob(checked.assetId) ?: return
        if (!cur.needsCheck || cur.state != DriveJobState.DONE || cur.mediaId != checked.mediaId ||
            cur.driveFileId != checked.driveFileId
        ) {
            return
        }
        if (reason == null) {
            // Nothing on screen changes, so nobody is told.
            val next = cur.copy(needsCheck = false)
            jobs[cur.assetId] = next
            jobStore.upsertJob(next)
            return
        }
        DriveLog.jobTransition(cur.assetId, cur.role, cur.state.value, DriveJobState.SKIPPED.value, reason)
        store(
            cur.copy(
                state = DriveJobState.SKIPPED,
                reason = reason,
                // As Drive has it now, like every other file that differs.
                md5 = checked.md5,
                expectedSize = checked.expectedSize,
                needsCheck = false,
                queueHidden = false,
                updatedAt = System.currentTimeMillis(),
            ),
        )
    }

    /**
     * P1-4 reconciliation: re-register a Drive-only file as done locally. The
     * local record was lost (build 106 "清除已完成" deleted done rows), so the
     * badge must come back without re-uploading anything.
     */
    override fun registerAdopted(job: DriveUploadJob): Boolean {
        val existing = jobs[job.assetId] ?: jobStore.getJob(job.assetId)
        if (existing != null) return false
        val adopted = job.copy(
            // A file on the phone is compared first (DriveAdoptionCheck).
            state = if (job.unchecked || job.differs) job.state else DriveJobState.DONE,
            queueHidden = !job.differs,
            kind = DriveUploadJob.KIND_MEDIA,
            updatedAt = System.currentTimeMillis(),
        )
        jobs[adopted.assetId] = adopted
        jobStore.upsertJob(adopted)
        DriveLog.jobTransition(adopted.assetId, adopted.role, "none", adopted.state.value, "adopted")
        emitState(adopted)
        return true
    }

    /** P1-4 reconciliation: wake the dispatcher so re-queued jobs start. */
    override fun kick() = dispatchNextIfIdle()

    /**
     * Queues the native `posts/<platform>_<postId>.json` task (build 110).
     *
     * De-duplicated by postKey through the single job id `post:<platform>:<postId>`;
     * a post whose files change again (content_changed) re-queues the same task.
     * It is the lowest priority in the queue so media bytes always go first.
     */
    fun enqueuePostJson(platform: String, postId: String, reason: String): Boolean {
        if (postJsonBuilder == null) return false
        val canonicalPlatform = platform.trim().lowercase()
        val canonicalPost = postId.trim()
        if (canonicalPlatform !in ALLOWED_PLATFORMS || canonicalPost.isEmpty()) return false
        val postKey = NativePostJsonBuilder.postKey(canonicalPlatform, canonicalPost)
        val files = jobs.values.count {
            it.kind == DriveUploadJob.KIND_MEDIA &&
                it.platform == canonicalPlatform &&
                it.postId == canonicalPost &&
                (it.state == DriveJobState.DONE || it.unchecked) &&
                !it.driveFileId.isNullOrBlank()
        }
        if (files == 0) return false
        val assetId = NativePostJsonBuilder.postAssetId(canonicalPlatform, canonicalPost)
        val current = jobs[assetId]
        val tagOnly = reason == "tags_changed"
        if (tagOnly && postTags?.enabled?.invoke() != true) return false
        if (current != null && current.state in setOf(
                DriveJobState.QUEUED,
                DriveJobState.UPLOADING,
                DriveJobState.VERIFYING,
                DriveJobState.WAITING_NETWORK,
                DriveJobState.WAITING_WIFI,
            )
        ) {
            // Already pending: the queued task will read the latest local data.
            if (reason == "cloud_thumb") {
                if (current.state == DriveJobState.UPLOADING || current.state == DriveJobState.VERIFYING) {
                    // Its body was built before this thumbnail existed.
                    rewriteAfterUpload.add(assetId)
                } else {
                    heldPosts.computeIfPresent(assetId) { _, _ -> 0L }
                    send(DriveSchedulerEvent.Wake)
                }
            }
            return false
        }
        val job = DriveUploadJob(
            assetId = assetId,
            mediaId = "",
            platform = canonicalPlatform,
            postId = canonicalPost,
            itemIndex = 0,
            role = if (tagOnly) "post_tags" else "post",
            driveFileId = current?.driveFileId,
            fileName = "posts/${canonicalPlatform}_$canonicalPost.json",
            mimeType = "application/json",
            downloadedAt = System.currentTimeMillis(),
            expectedSize = 0L,
            kind = DriveUploadJob.KIND_POST,
        )
        DriveLog.postEnqueue(postKey, files, reason)
        if (thumbsPending != null && (reason == "complete" || reason == "cloud_thumb")) heldPosts[assetId] = 0L
        send(DriveSchedulerEvent.Enqueue(listOf(job)))
        return true
    }

    /**
     * P1-4 "云端缺失" 重新备份: re-queue the CLOUD_MISSING jobs of a post (or a
     * single asset) that still have a local file. Returns the number re-queued;
     * caller distinguishes "both missing" from "enqueued" by targets count.
     */
    fun rebackupMissing(platform: String, postId: String?): Int {
        val targets = jobs.values.filter {
            it.state == DriveJobState.CLOUD_MISSING && !it.deletedMissing &&
                it.platform == platform &&
                (postId == null || it.postId == postId)
        }
        var enqueued = 0
        for (job in targets) {
            val present = try {
                mediaResolver(job.mediaId) != null
            } catch (_: Throwable) {
                false
            }
            if (present) {
                // build 111: drop the stale session/drive file so the re-backup
                // cannot "resume" a session whose file already landed in trash.
                updateJobState(
                    job,
                    DriveJobState.QUEUED,
                    reason = null,
                    driveFileId = null,
                    sessionUri = null,
                    updatedAt = nextOrderTs(),
                )
                enqueued++
            }
        }
        DriveLog.d(
            "[DRIVE] queue_rebackup post=${if (postId == null) "all" else DriveLog.shortHash("$platform:$postId")} " +
                "targets=${targets.size} enqueued=$enqueued no_local=${targets.size - enqueued}"
        )
        if (enqueued > 0) dispatchNextIfIdle()
        return enqueued
    }

    /** Number of CLOUD_MISSING jobs currently held (for re-backup target detection). */
    fun countCloudMissing(platform: String, postId: String?): Int = jobs.values.count {
        it.state == DriveJobState.CLOUD_MISSING && !it.deletedMissing &&
            it.platform == platform &&
            (postId == null || it.postId == postId)
    }

    fun snapshot(): List<DriveUploadJob> {
        if (jobs.isNotEmpty()) {
            return jobs.values.sortedByDescending { it.downloadedAt }
        }
        return try {
            jobStore.getAllJobs().also { loaded ->
                loaded.forEach { jobs[it.assetId] = it }
            }
        } catch (_: Throwable) {
            emptyList()
        }
    }

    // 本轮活跃统计（仅限 Actor 线程读写）：从转为活跃开始，到全部空闲为止，不跨轮次累计
    private val roundAssetIds = LinkedHashSet<String>()
    private var roundActive = false

    fun notificationSummary(): DriveNotificationSummary = notificationSnapshot

    private fun computeNotificationSummary(): DriveNotificationSummary {
        val nonTerminal = jobs.values.filter {
            !it.state.isTerminal &&
                !(it.state == DriveJobState.DONE && it.reason == "existing")
        }
        if (nonTerminal.isNotEmpty()) {
            if (!roundActive) {
                roundAssetIds.clear()
                roundActive = true
            }
            for (j in nonTerminal) {
                roundAssetIds.add(j.assetId)
            }
        } else {
            roundActive = false
        }
        val relevant = roundAssetIds.mapNotNull { jobs[it] }.filter {
            it.state != DriveJobState.CANCELLED &&
                it.state != DriveJobState.SKIPPED &&
                !(it.state == DriveJobState.DONE && it.reason == "existing")
        }
        val activeCount = nonTerminal.size
        val doneCount = relevant.count { it.state == DriveJobState.DONE }
        val failedCount = relevant.count { it.state == DriveJobState.FAILED }
        val runningCount = jobs.values.count {
            it.state == DriveJobState.UPLOADING || it.state == DriveJobState.VERIFYING
        }
        val totalBytes = relevant.sumOf { if (it.expectedSize > 0) it.expectedSize else 0L }
        val uploadedBytes = relevant.sumOf {
            if (it.state == DriveJobState.DONE) it.expectedSize else it.uploadedBytes
        }
        return DriveNotificationSummary(
            activeCount = activeCount,
            doneCount = doneCount,
            totalCount = relevant.size,
            totalBytes = totalBytes,
            uploadedBytes = uploadedBytes,
            pausedReason = queuePausedReason,
            isIdle = activeCount == 0,
            failedCount = failedCount,
            networkValidated = networkChecker.isDefaultNetworkValidated(),
            runningCount = runningCount,
            wifiOnly = wifiOnly,
            unmetered = networkChecker.isDefaultNetworkUnmetered(),
        )
    }

    private fun updateJobState(
        cur: DriveUploadJob,
        newState: DriveJobState,
        reason: String? = cur.reason,
        driveFileId: String? = cur.driveFileId,
        uploadedBytes: Long = cur.uploadedBytes,
        updatedAt: Long = System.currentTimeMillis(),
        md5: String? = cur.md5,
        sessionUri: String? = cur.sessionUri,
        successAccount: String? = null,
        successAt: Long? = null,
    ): DriveUploadJob {
        if (!DriveJobState.isValidTransition(cur.state, newState)) {
            DriveLog.w("illegal_transition asset=${DriveLog.shortHash(cur.assetId)} ${cur.state.value}->${newState.value} reason=${reason ?: "none"}")
            return cur
        }
        if (cur.state != newState || cur.reason != reason) {
            DriveLog.jobTransition(cur.assetId, cur.role, cur.state.value, newState.value, reason)
        }
        val preserveReceipt = newState == DriveJobState.DONE &&
            cur.state == DriveJobState.DONE && driveFileId == cur.driveFileId && md5 == cur.md5
        val next = cur.copy(
            state = newState,
            reason = reason,
            driveFileId = driveFileId,
            uploadedBytes = uploadedBytes,
            updatedAt = updatedAt,
            completedAt = if (newState.isTerminal) cur.completedAt ?: updatedAt else null,
            // Until the file was compared, this is the MD5 of the Drive file. It
            // must not vouch for the content when that file comes back.
            md5 = md5.takeUnless { newState == DriveJobState.CLOUD_MISSING && (cur.differs || cur.unchecked) },
            sessionUri = sessionUri,
            // A removed entry that is backed up again is shown again.
            queueHidden = cur.queueHidden && newState.isTerminal,
            uploadSuccessAt = successAt ?: cur.uploadSuccessAt.takeIf { preserveReceipt },
            uploadSuccessAccount = successAccount ?: cur.uploadSuccessAccount.takeIf { preserveReceipt },
            uploadSuccessFileId = if (successAt != null) driveFileId else cur.uploadSuccessFileId.takeIf { preserveReceipt },
            uploadSuccessMd5 = if (successAt != null) md5 else cur.uploadSuccessMd5.takeIf { preserveReceipt },
            uploadSuccessSize = if (successAt != null) uploadedBytes else cur.uploadSuccessSize.takeIf { preserveReceipt },
            // Uploaded again with a receipt. Without one the check still decides.
            needsCheck = cur.needsCheck && successAt == null,
        )
        jobs[next.assetId] = next
        jobStore.upsertJob(next)
        emitState(next)
        return next
    }

    private fun deleteIdOf(assetId: String) = "delete:$assetId"

    /** The delete of [assetId] that is running, waiting, or failed and may be retried. */
    private fun pendingDeleteOf(assetId: String): DriveUploadJob? =
        jobs[deleteIdOf(assetId)]?.takeIf { !it.state.isTerminal || it.state == DriveJobState.FAILED }

    private fun cancelDelete(job: DriveUploadJob) {
        DriveLog.d("[DRIVE] cloud_delete state=superseded asset=${DriveLog.shortHash(job.mediaId)}")
        updateJobState(job, DriveJobState.CANCELLED, reason = "cancelled")
    }

    /** The file a delete was meant for has been saved again and waits for its upload. */
    private fun isSuperseded(delete: DriveUploadJob): Boolean =
        delete.kind == DriveUploadJob.KIND_DELETE && !delete.mediaId.startsWith("post:") &&
            jobs[delete.mediaId]?.state?.isTerminal == false

    private fun cancelTargetOf(delete: DriveUploadJob) {
        val target = jobs[delete.mediaId]
        if (target != null && !target.state.isTerminal) {
            if (activeAssetId == target.assetId) {
                activeCoroutineJob?.cancel()
                activeCoroutineJob = null
                activeAssetId = null
                networkWaiter?.cancel()
                networkWaiter = null
            }
            updateJobState(target, DriveJobState.CANCELLED, reason = "cancelled")
        }
    }

    private fun queueNew(job: DriveUploadJob) {
        val queued = job.copy(
            state = DriveJobState.QUEUED,
            reason = null,
            updatedAt = nextOrderTs(),
        )
        DriveLog.jobTransition(queued.assetId, queued.role, "none", queued.state.value, null)
        jobs[queued.assetId] = queued
        jobStore.upsertJob(queued)
        emitState(queued)
    }

    private fun hasDeleteRecord(job: DriveUploadJob): Boolean = jobs.values.any {
        it.kind == DriveUploadJob.KIND_DELETE && it.platform == job.platform && it.postId == job.postId
    }

    private fun store(job: DriveUploadJob) {
        jobs[job.assetId] = job
        jobStore.upsertJob(job)
        emitState(job)
    }

    /**
     * Asks Drive in one request for every file that waits for it. Without an
     * answer the files keep waiting: nothing is uploaded on a guess.
     */
    private fun confirmCopies() {
        confirmTimer?.cancel()
        confirmTimer = null
        if (confirming) return
        val waiting = jobs.values.filter { it.awaitsCopy }.associate { it.assetId to it.driveFileId.orEmpty() }
        if (waiting.isEmpty()) return
        if (!networkChecker.isDefaultNetworkValidated()) {
            confirmLater(confirmRetryMs)
            return
        }
        confirming = true
        scope.launch(Dispatchers.IO) {
            val states = try {
                apiClient.getFileStates(waiting.values, tokenProvider)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                emptyMap()
            }
            send(DriveSchedulerEvent.CopiesChecked(waiting, states))
        }
    }

    private fun confirmLater(delayMs: Long) {
        confirmTimer?.cancel()
        confirmTimer = scope.launch {
            delay(delayMs)
            send(DriveSchedulerEvent.ConfirmCopies)
        }
    }

    private fun onCopiesChecked(event: DriveSchedulerEvent.CopiesChecked) {
        confirming = false
        val kept = mutableListOf<DriveUploadJob>()
        var gone = 0
        var unknown = 0
        for ((assetId, fileId) in event.fileIds) {
            val cur = jobs[assetId] ?: continue
            // Changed meanwhile, or deleted again: the answer no longer matters.
            if (!cur.awaitsCopy || cur.driveFileId != fileId || pendingDeleteOf(assetId) != null) continue
            when (event.states[fileId]) {
                "ok" -> {
                    val finished = cur.reason == DriveUploadJob.CONFIRM_COPY
                    val next = cur.copy(
                        state = if (finished) DriveJobState.DONE else DriveJobState.SKIPPED,
                        reason = if (finished) null else DriveUploadJob.PENDING_CHECK,
                        updatedAt = System.currentTimeMillis(),
                    )
                    store(next)
                    kept.add(next)
                }
                "cloud_trashed", "cloud_not_found" -> {
                    gone++
                    val size = try {
                        mediaResolver(cur.mediaId)?.size
                    } catch (_: Exception) {
                        null
                    }
                    queueNew(
                        cur.copy(
                            driveFileId = null, folderId = null, sessionUri = null, md5 = null,
                            uploadedBytes = 0L, expectedSize = size ?: cur.expectedSize,
                            queueHidden = false, localDeletedAt = null, completedAt = null,
                            uploadSuccessAt = null, uploadSuccessAccount = null, uploadSuccessFileId = null,
                            uploadSuccessMd5 = null, uploadSuccessSize = null,
                        ),
                    )
                }
                else -> unknown++
            }
        }
        DriveLog.d("[DRIVE] copy_check files=${event.fileIds.size} ok=${kept.size} gone=$gone unknown=$unknown")
        for (job in kept.distinctBy { it.platform to it.postId }) {
            // The post file may have been trashed before the post was saved again.
            if (jobs[deleteIdOf(NativePostJsonBuilder.postAssetId(job.platform, job.postId))] != null) {
                maybeEnqueuePostJson(job)
            }
        }
        if (unknown > 0) {
            confirmLater((confirmRetryMs shl confirmFailures.coerceAtMost(4)).coerceAtMost(15 * 60_000L))
            confirmFailures++
        } else {
            confirmFailures = 0
            // Files that began to wait during the request.
            confirmCopies()
        }
        dispatchNextIfIdle()
    }

    private fun processEvent(event: DriveSchedulerEvent) {
        when (event) {
            is DriveSchedulerEvent.Sync -> Unit
            is DriveSchedulerEvent.Wake -> dispatchNextIfIdle()
            is DriveSchedulerEvent.ConfirmCopies -> confirmCopies()
            is DriveSchedulerEvent.CopiesChecked -> onCopiesChecked(event)
            is DriveSchedulerEvent.Restore -> {
                jobStore.cleanupOldRecords()
                val stored = jobStore.getAllJobs()
                for (j in stored) {
                    val restored = if (!j.state.isTerminal && j.state != DriveJobState.QUEUED) {
                        j.copy(state = DriveJobState.QUEUED, reason = null, updatedAt = nextOrderTs()).also {
                            jobStore.upsertJob(it)
                        }
                    } else {
                        j
                    }
                    jobs[restored.assetId] = restored
                }
                confirmCopies()
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.Enqueue -> {
                var newToConfirm = false
                for (j in event.jobs) {
                    val existing = jobs[j.assetId] ?: jobStore.getJob(j.assetId)
                    if (j.kind == DriveUploadJob.KIND_DELETE) cancelTargetOf(j)
                    if (existing != null && !existing.state.isTerminal) {
                        continue
                    }
                    // Only a file on the phone can be compared with the one on Drive.
                    if (existing?.unverified == true && mediaResolver(j.mediaId) == null) continue
                    var deleting = false
                    if (j.kind == DriveUploadJob.KIND_MEDIA) {
                        pendingDeleteOf(j.assetId)?.let { delete ->
                            // A running delete may already have trashed the copy: the
                            // new file is uploaded after it, whatever the old record says.
                            deleting = delete.assetId == activeAssetId
                            if (deleting) {
                                val linked = delete.copy(driveFileId = existing?.driveFileId ?: delete.driveFileId)
                                jobs[linked.assetId] = linked
                                jobStore.upsertJob(linked)
                                DriveLog.d("[DRIVE] resave asset=${DriveLog.shortHash(j.assetId)} delete=running")
                            } else {
                                cancelDelete(delete)
                            }
                        }
                    }
                    if (j.kind == DriveUploadJob.KIND_MEDIA && !deleting &&
                        existing != null &&
                        (existing.state == DriveJobState.DONE || existing.unchecked) &&
                        !existing.driveFileId.isNullOrBlank()
                    ) {
                        // Only a delete task can have taken the copy away. Any
                        // other post that is saved again asks Drive for nothing.
                        val confirm = !existing.awaitsCopy && hasDeleteRecord(j)
                        newToConfirm = newToConfirm || confirm
                        val moved = existing.mediaId != j.mediaId && j.mediaId.isNotBlank()
                        if (moved || confirm) {
                            store(
                                existing.copy(
                                    mediaId = j.mediaId.ifBlank { existing.mediaId },
                                    state = if (confirm) DriveJobState.SKIPPED else existing.state,
                                    reason = when {
                                        !confirm -> existing.reason
                                        existing.unchecked -> DriveUploadJob.CONFIRM_COPY_CHECK
                                        else -> DriveUploadJob.CONFIRM_COPY
                                    },
                                    updatedAt = nextOrderTs(),
                                ),
                            )
                        }
                        continue
                    }
                    queueNew(j)
                }
                if (newToConfirm) confirmCopies()
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.CancelDeletes -> {
                for (job in jobs.values.toList()) {
                    if (job.kind == DriveUploadJob.KIND_DELETE &&
                        job.platform == event.platform &&
                        job.postId == event.postId &&
                        job.assetId != activeAssetId &&
                        (!job.state.isTerminal || job.state == DriveJobState.FAILED)
                    ) {
                        cancelDelete(job)
                    }
                }
                notifyIdleChanged()
            }
            is DriveSchedulerEvent.Cancel -> {
                val cur = jobs[event.assetId]
                val outcome = when {
                    cur == null -> "not_found"
                    cur.state == DriveJobState.CLOUD_MISSING -> "hidden"
                    cur.state.isTerminal && cur.state != DriveJobState.FAILED -> "ignored"
                    else -> "cancelled"
                }
                DriveLog.d(
                    "[DRIVE] queue_remove asset=${DriveLog.shortHash(event.assetId)} " +
                        "state=${cur?.state?.value ?: "none"} result=$outcome"
                )
                if (cur == null || outcome == "ignored") return
                heldPosts.remove(event.assetId)
                if (outcome == "hidden") {
                    // The backup record stays: the file is still missing in the
                    // cloud, and its badge must keep saying so.
                    if (cur.queueHidden) return
                    val hidden = cur.copy(queueHidden = true)
                    jobs[hidden.assetId] = hidden
                    jobStore.upsertJob(hidden)
                    emitState(hidden)
                    return
                }
                if (activeAssetId == event.assetId) {
                    activeCoroutineJob?.cancel()
                    activeCoroutineJob = null
                    activeAssetId = null
                }
                updateJobState(cur, DriveJobState.CANCELLED, reason = "cancelled")
                notifyIdleChanged()
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.RemoveAllFailed -> {
                for (cur in jobs.values.toList()) {
                    if (cur.state == DriveJobState.FAILED) {
                        updateJobState(cur, DriveJobState.CANCELLED, reason = "cancelled")
                    }
                }
                notifyIdleChanged()
            }
            is DriveSchedulerEvent.CancelAllQueued -> {
                activeCoroutineJob?.cancel()
                activeCoroutineJob = null
                activeAssetId = null
                networkWaiter?.cancel()
                networkWaiter = null
                for (cur in jobs.values.toList()) {
                    if (!cur.state.isTerminal) {
                        updateJobState(cur, DriveJobState.CANCELLED, reason = "cancelled")
                    }
                }
                notifyIdleChanged()
            }
            is DriveSchedulerEvent.Retry -> {
                val cur = jobs[event.assetId] ?: jobStore.getJob(event.assetId) ?: return
                if (cur.state != DriveJobState.FAILED &&
                    cur.state != DriveJobState.SKIPPED &&
                    cur.state != DriveJobState.CANCELLED &&
                    cur.state != DriveJobState.CLOUD_MISSING || cur.unverified
                ) {
                    return
                }
                if (queuePausedReason == "storage_quota_exceeded" || queuePausedReason == "needs_reauth") {
                    queuePausedReason = null
                }
                updateJobState(
                    cur,
                    DriveJobState.QUEUED,
                    reason = null,
                    driveFileId = cur.driveFileId.takeIf { cur.kind == DriveUploadJob.KIND_POST },
                    sessionUri = null,
                    updatedAt = nextOrderTs(),
                )
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.RetryAllFailed -> {
                if (queuePausedReason == "storage_quota_exceeded") {
                    queuePausedReason = null
                }
                for (cur in jobs.values.toList()) {
                    // Skipped files are handled one by one. Taking one along would
                    // drop its reason and its link to the file on Drive.
                    if (cur.state == DriveJobState.FAILED) {
                        updateJobState(
                            cur,
                            DriveJobState.QUEUED,
                            reason = null,
                            driveFileId = cur.driveFileId.takeIf { cur.kind == DriveUploadJob.KIND_POST },
                            sessionUri = null,
                            updatedAt = nextOrderTs(),
                        )
                    }
                }
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.ClearCompleted -> {
                hideCompletedNow()
                eventListener(
                    DriveUploadProgressEvent(
                        type = "queue_cleared",
                        assetId = "",
                        state = DriveJobState.DONE,
                        uploadedBytes = 0L,
                        totalBytes = 0L,
                    ),
                )
            }
            is DriveSchedulerEvent.ClearAll -> {
                activeCoroutineJob?.cancel()
                activeCoroutineJob = null
                activeAssetId = null
                queuePausedReason = null
                heldPosts.clear()
                rewriteAfterUpload.clear()
                removedByPost.clear()
                val known = jobStore.getAllJobs().count { it.kind == DriveUploadJob.KIND_MEDIA }
                jobs.clear()
                jobStore.clearAllJobs()
                DriveLog.jobsRemoved(known, "clear_all")
                eventListener(
                    DriveUploadProgressEvent(
                        type = "queue_cleared",
                        assetId = "",
                        state = DriveJobState.DONE,
                        uploadedBytes = 0L,
                        totalBytes = 0L,
                    ),
                )
                notifyIdleChanged()
            }
            is DriveSchedulerEvent.SetWifiOnly -> {
                wifiOnly = event.enabled
                pauseActiveForMeteredNetwork()
                if (!wifiOnly) {
                    for (cur in jobs.values.toList()) {
                        if (cur.state == DriveJobState.WAITING_WIFI) {
                            updateJobState(cur, DriveJobState.QUEUED, reason = null, updatedAt = nextOrderTs())
                        }
                    }
                    networkWaiter?.complete(Unit)
                    networkWaiter = null
                    dispatchNextIfIdle()
                }
            }
            is DriveSchedulerEvent.PauseQueue -> {
                activeAssetId?.let { id ->
                    activeCoroutineJob?.cancel()
                    activeCoroutineJob = null
                    activeAssetId = null
                    jobs[id]?.let { cur ->
                        if (!cur.state.isTerminal) {
                            updateJobState(cur, DriveJobState.QUEUED, reason = event.reason)
                        }
                    }
                }
                queuePausedReason = event.reason
                emitPaused(event.reason)
                notifyIdleChanged()
            }
            is DriveSchedulerEvent.ResumeQueue -> {
                queuePausedReason = null
                confirmCopies()
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.NetworkChanged -> {
                lastNetworkChangeAtMs = System.currentTimeMillis()
                confirmCopies()
                pauseActiveForMeteredNetwork()
                if (networkAllows()) {
                    // Preserve original updatedAt order so waiting jobs resume serially in order.
                    for (cur in jobs.values.sortedBy { it.updatedAt }) {
                        if (cur.state == DriveJobState.WAITING_NETWORK || cur.state == DriveJobState.WAITING_WIFI) {
                            updateJobState(cur, DriveJobState.QUEUED, reason = null, updatedAt = cur.updatedAt)
                        }
                    }
                    networkWaiter?.complete(Unit)
                    networkWaiter = null
                    dispatchNextIfIdle()
                }
            }
            is DriveSchedulerEvent.WorkerFinished -> {
                if (activeAssetId == event.assetId) {
                    activeAssetId = null
                    activeCoroutineJob = null
                }
                if (event.pauseQueueReason != null) {
                    jobs[event.assetId]?.let { cur ->
                        updateJobState(cur, DriveJobState.QUEUED, reason = event.pauseQueueReason)
                    }
                    queuePausedReason = event.pauseQueueReason
                    emitPaused(event.pauseQueueReason)
                    notifyIdleChanged()
                    return
                }
                val cur = jobs[event.assetId]?.let { job ->
                    event.cloudSize?.let { job.copy(expectedSize = it) } ?: job
                }
                if (cur != null && cur.reason != "cancelled") {
                    // Saved again while the delete ran: the record now belongs to the new file.
                    val superseded = isSuperseded(cur)
                    if (superseded && event.state == DriveJobState.DONE) {
                        cur.driveFileId?.let { (jobStore as? DriveUploadStore)?.markRemoteMediaTrashed(it) }
                    } else if (cur.kind == DriveUploadJob.KIND_DELETE && event.state == DriveJobState.DONE) {
                        val target = cur.mediaId
                        jobs.remove(target)
                        val cache = jobStore as? DriveUploadStore
                        if (cache != null) {
                            if (target.startsWith("post:")) {
                                cache.getPostCacheByKey(target.removePrefix("post:"))?.let {
                                    cache.deletePostCache(it.driveFileId)
                                }
                            } else {
                                cache.getJob(target)?.driveFileId?.let { cache.markRemoteMediaTrashed(it) }
                            }
                        }
                        jobStore.deleteJob(target)
                        if (!target.startsWith("post:")) removedByPost.merge("${cur.platform}:${cur.postId}", 1, Int::plus)
                    }
                    val receiptAccount = event.uploadSuccessAccount?.takeIf {
                        event.state == DriveJobState.DONE && it == uploadAccountKey()
                    }
                    val updated = updateJobState(
                        cur = cur,
                        // A retry of this delete would remove the new file's copy.
                        newState = if (superseded && event.state == DriveJobState.FAILED) {
                            DriveJobState.CANCELLED
                        } else {
                            event.state
                        },
                        reason = event.reason,
                        driveFileId = event.driveFileId ?: cur.driveFileId,
                        uploadedBytes = if (event.uploadedBytes > 0) event.uploadedBytes else cur.uploadedBytes,
                        md5 = event.md5 ?: cur.md5,
                        successAccount = receiptAccount,
                        successAt = event.uploadSuccessAt?.takeIf { receiptAccount != null },
                    )
                    if (updated.kind == DriveUploadJob.KIND_DELETE && jobs.values.none {
                            it.kind == DriveUploadJob.KIND_DELETE && !it.state.isTerminal &&
                                it.platform == updated.platform && it.postId == updated.postId
                        }
                    ) {
                        // One line for the post, not one for each file.
                        val post = "${updated.platform}:${updated.postId}"
                        removedByPost.remove(post)?.let { DriveLog.jobsRemoved(it, "drive_delete", post) }
                    }
                    if (updated.kind == DriveUploadJob.KIND_POST &&
                        rewriteAfterUpload.remove(updated.assetId) &&
                        updated.state == DriveJobState.DONE
                    ) {
                        enqueuePostJson(updated.platform, updated.postId, "cloud_thumb")
                    }
                    if (updated.kind == DriveUploadJob.KIND_POST && postTags != null) {
                        val key = NativePostJsonBuilder.postKey(updated.platform, updated.postId)
                        if (updated.state == DriveJobState.DONE) {
                            // Compare only after the actor commits DONE. Notifications during
                            // upload coalesce, and a later edit sees a terminal job.
                            scope.launch(Dispatchers.IO) {
                                try {
                                    if (postTags.enabled() && postTags.needsUpdate(key)) {
                                        enqueuePostJson(updated.platform, updated.postId, "tags_changed")
                                    }
                                } catch (_: Exception) {
                                    DriveLog.w("[DRIVE] tags_recheck_failed post=${DriveLog.shortHash(key)}")
                                }
                            }
                        } else if (updated.state == DriveJobState.FAILED) {
                            DriveLog.w("[DRIVE] tags_write_failed post=${DriveLog.shortHash(key)}")
                        }
                    }
                    if (updated.state == DriveJobState.DONE) {
                        if (updated.kind == DriveUploadJob.KIND_DELETE) {
                            val target = updated.mediaId
                            if (!target.startsWith("post:") &&
                                jobs["delete:${NativePostJsonBuilder.postAssetId(updated.platform, updated.postId)}"] == null &&
                                jobs.values.none {
                                    it.kind == DriveUploadJob.KIND_DELETE &&
                                        it.platform == updated.platform && it.postId == updated.postId &&
                                        !it.state.isTerminal
                                }
                            ) {
                                enqueuePostJson(updated.platform, updated.postId, "cloud_delete")
                            }
                        } else {
                            maybeEnqueuePostJson(updated)
                        }
                    }
                }
                dispatchNextIfIdle()
            }
        }
    }

    private fun pauseActiveForMeteredNetwork() {
        if (!wifiOnly || networkChecker.isDefaultNetworkUnmetered()) return
        val job = activeAssetId?.let(jobs::get) ?: return
        activeCoroutineJob?.cancel()
        activeCoroutineJob = null
        activeAssetId = null
        networkWaiter?.cancel()
        networkWaiter = null
        updateJobState(job, DriveJobState.WAITING_WIFI, reason = "waiting_wifi")
        notifyIdleChanged()
    }

    private fun dispatchNextIfIdle() {
        if (activeAssetId != null) return
        if (queuePausedReason != null) {
            notifyIdleChanged()
            return
        }
        // A delete put back into the queue by a pause, a network change or a
        // restart would now run after the upload and remove its copy.
        jobs.values.filter { it.state == DriveJobState.QUEUED && isSuperseded(it) }.forEach(::cancelDelete)
        val next = nextQueued()
        if (next == null) {
            notifyIdleChanged()
            return
        }

        // Check network & Wi-Fi constraint before starting worker
        if (!networkChecker.isDefaultNetworkValidated()) {
            updateJobState(next, DriveJobState.WAITING_NETWORK, reason = "network_unavailable")
            notifyIdleChanged()
            return
        }
        if (wifiOnly && !networkChecker.isDefaultNetworkUnmetered()) {
            updateJobState(next, DriveJobState.WAITING_WIFI, reason = "waiting_wifi")
            notifyIdleChanged()
            return
        }

        activeAssetId = next.assetId
        val uploading = updateJobState(next, DriveJobState.UPLOADING, reason = null)
        notifyIdleChanged()

        activeCoroutineJob = scope.launch(Dispatchers.IO) {
            runWorker(uploading)
        }
    }

    private fun nextQueued(): DriveUploadJob? {
        holdTimer?.cancel()
        holdTimer = null
        // The posts JSON task is the lowest priority: its bytes are tiny but
        // it must never delay a user's media upload.
        val (posts, others) = jobs.values
            .filter { it.state == DriveJobState.QUEUED }
            .sortedBy { it.updatedAt }
            .partition { it.kind == DriveUploadJob.KIND_POST }
        others.firstOrNull()?.let {
            // Thumbnails wait for the media too, so the time starts over.
            heldPosts.replaceAll { _, _ -> 0L }
            return it
        }
        val now = System.currentTimeMillis()
        var started = false
        var wakeAt = Long.MAX_VALUE
        for (post in posts) {
            val until = heldPosts[post.assetId] ?: return post
            val pending = try {
                thumbsPending?.invoke(post.platform, post.postId) == true
            } catch (_: Exception) {
                false
            }
            if (!pending || until in 1..now) {
                heldPosts.remove(post.assetId)
                return post
            }
            if (until == 0L) {
                heldPosts[post.assetId] = now + postHoldMs
                started = true
            }
            wakeAt = minOf(wakeAt, heldPosts.getValue(post.assetId))
        }
        if (wakeAt != Long.MAX_VALUE) {
            holdTimer = scope.launch {
                delay((wakeAt - now).coerceAtLeast(1L))
                send(DriveSchedulerEvent.Wake)
            }
        }
        if (started) holdSignal.trySend(Unit)
        return null
    }

    private suspend fun awaitNetworkConstraint(job: DriveUploadJob) {
        while (true) {
            if (!networkChecker.isDefaultNetworkValidated()) {
                val deferred = CompletableDeferred<Unit>()
                networkWaiter = deferred
                if (networkChecker.isDefaultNetworkValidated()) {
                    networkWaiter = null
                    continue
                }
                jobs[job.assetId]?.let { cur ->
                    if (!cur.state.isTerminal) {
                        updateJobState(cur, DriveJobState.WAITING_NETWORK, reason = "network_unavailable")
                    }
                }
                deferred.await()
                continue
            }
            if (wifiOnly && !networkChecker.isDefaultNetworkUnmetered()) {
                val deferred = CompletableDeferred<Unit>()
                networkWaiter = deferred
                if (networkChecker.isDefaultNetworkUnmetered()) {
                    networkWaiter = null
                    continue
                }
                jobs[job.assetId]?.let { cur ->
                    if (!cur.state.isTerminal) {
                        updateJobState(cur, DriveJobState.WAITING_WIFI, reason = "waiting_wifi")
                    }
                }
                deferred.await()
                continue
            }
            return
        }
    }

    private suspend fun runDeleteWorker(job: DriveUploadJob) {
        while (true) {
            try {
                awaitNetworkConstraint(job)
                val trashed = apiClient.trashByAssetId(job.mediaId, tokenProvider)
                DriveLog.d("[DRIVE] cloud_delete state=done trashed=$trashed")
                send(DriveSchedulerEvent.WorkerFinished(job.assetId, DriveJobState.DONE))
                return
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (error is IOException && !networkChecker.isDefaultNetworkValidated()) continue
                val reason = (error as? DriveApiException)?.code ?: "cloud_delete_failed"
                DriveLog.d("[DRIVE] cloud_delete state=failed reason=$reason")
                send(DriveSchedulerEvent.WorkerFinished(job.assetId, DriveJobState.FAILED, reason))
                return
            }
        }
    }

    /**
     * The search index of Drive can list a file for a while after it was trashed,
     * so the copies of an asset that has been deleted are asked for by id.
     */
    private suspend fun existingCopies(assetId: String): List<DriveExistingFile> {
        val copies = apiClient.findCopies(assetId, tokenProvider)
        if (jobs[deleteIdOf(assetId)] == null) return copies
        val states = apiClient.getFileStates(copies.map { it.id }, tokenProvider)
        return copies.filter { copy ->
            when (states[copy.id]) {
                "ok" -> true
                "cloud_trashed", "cloud_not_found" -> false
                else -> throw DriveApiException("copy_check_failed", "copy state unknown", 503)
            }
        }
    }

    /** Done when a copy on Drive is identical, otherwise skipped with the kind of difference. */
    private suspend fun finishAgainstCloud(
        job: DriveUploadJob,
        local: ResolvedDriveSource,
        copies: List<DriveExistingFile>,
    ): DriveSchedulerEvent.WorkerFinished {
        val sameSize = copies.filter { it.size == local.size }
        val md5 = if (sameSize.any { !it.md5Checksum.isNullOrBlank() }) {
            withContext(Dispatchers.IO) { driveSourceMd5(local.source) }
        } else {
            null
        }
        val same = sameSize.firstOrNull { it.md5Checksum.isNullOrBlank() || it.md5Checksum.equals(md5, ignoreCase = true) }
            ?: withContext(Dispatchers.IO) {
                copies.firstOrNull { sameAsBackup(local.source, local.size, it.md5Checksum, it.size, jobStore) }
            }
        if (same != null) {
            return DriveSchedulerEvent.WorkerFinished(
                assetId = job.assetId,
                state = DriveJobState.DONE,
                reason = "existing",
                driveFileId = same.id,
                uploadedBytes = same.size.takeIf { it > 0 } ?: local.size,
                md5 = same.md5Checksum,
                cloudSize = same.size.takeIf { it > 0 && it != local.size },
            )
        }
        val largest = copies.maxBy { it.size }
        val reason = when {
            sameSize.isNotEmpty() -> DriveUploadJob.LOCAL_MD5
            local.size < largest.size -> DriveUploadJob.LOCAL_SMALLER
            else -> DriveUploadJob.LOCAL_LARGER
        }
        DriveLog.d("[DRIVE] upload_blocked asset=${DriveLog.shortHash(job.assetId)} reason=$reason copies=${copies.size}")
        return DriveSchedulerEvent.WorkerFinished(
            assetId = job.assetId,
            state = DriveJobState.SKIPPED,
            reason = reason,
            driveFileId = largest.id,
            md5 = largest.md5Checksum,
            cloudSize = largest.size,
        )
    }

    private suspend fun runWorker(job: DriveUploadJob) {
        val receiptAccount = uploadAccountKey()
        if (job.kind == DriveUploadJob.KIND_DELETE) {
            runDeleteWorker(job)
            return
        }
        if (job.kind == DriveUploadJob.KIND_POST) {
            runPostJsonWorker(job)
            return
        }
        var retryCount = 0
        while (true) {
            try {
                awaitNetworkConstraint(job)
                val resolved = mediaResolver(job.mediaId)
                if (resolved == null) {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.SKIPPED,
                            reason = "source_missing",
                        ),
                    )
                    return
                }

                val copies = existingCopies(job.assetId)
                if (copies.isNotEmpty()) {
                    // Whatever is on Drive stays as it is: the local file may be
                    // a compressed replacement of the original kept there.
                    send(finishAgainstCloud(job, resolved, copies))
                    return
                }

                val folderId = apiClient.ensureMediaFolderPath(
                    platform = job.platform,
                    tokenProvider = tokenProvider,
                    folderCache = folderCache,
                    verifyCached = true,
                )

                val props = DriveApiClient.buildMediaAppProperties(
                    platform = job.platform,
                    postId = job.postId,
                    itemIndex = job.itemIndex,
                    role = job.role,
                )
                val sessionJob = jobs[job.assetId] ?: job
                val resumeSession = sessionJob.folderId == folderId &&
                    !apiClient.updatesExistingFile(sessionJob.sessionUri)

                val res = apiClient.uploadSourceResumable(
                    uploadId = job.assetId,
                    source = resolved.source,
                    sourceLabel = "media:${job.mediaId}",
                    fileName = job.fileName.ifBlank { resolved.fileName },
                    mimeType = job.mimeType.ifBlank { resolved.mimeType },
                    folderId = folderId,
                    assetId = job.assetId,
                    tokenProvider = tokenProvider,
                    appProperties = props,
                    initialSessionUri = sessionJob.sessionUri.takeIf { resumeSession },
                    folderRecovery = {
                        folderCache.clearAllFolders()
                        apiClient.ensureMediaFolderPath(
                            platform = job.platform,
                            tokenProvider = tokenProvider,
                            folderCache = folderCache,
                            verifyCached = true,
                        )
                    },
                    networkChecker = networkChecker,
                    waitForNetwork = { awaitNetworkConstraint(job) },
                    backoffSeconds = backoffSeconds,
                    onSessionCreated = { newUri ->
                        jobs[job.assetId]?.let { cur ->
                            val withUri = cur.copy(
                                sessionUri = newUri,
                                folderId = folderId,
                                updatedAt = System.currentTimeMillis(),
                            )
                            jobs[job.assetId] = withUri
                            jobStore.upsertJob(withUri)
                        }
                    },
                    onProgress = { uploaded, total, _, _ ->
                        jobs[job.assetId]?.let { cur ->
                            if (cur.state.isTerminal) return@let
                            val updated = cur.copy(
                                uploadedBytes = uploaded,
                                expectedSize = total,
                                updatedAt = System.currentTimeMillis(),
                            )
                            jobs[job.assetId] = updated
                            jobStore.upsertJob(updated)
                            val now = System.currentTimeMillis()
                            val lastEmit = lastProgressEmitMs[job.assetId] ?: 0L
                            if (now - lastEmit >= 500L || uploaded >= total) {
                                lastProgressEmitMs[job.assetId] = now
                                eventListener(
                                    DriveUploadProgressEvent(
                                        type = "job_progress",
                                        assetId = job.assetId,
                                        state = DriveJobState.UPLOADING,
                                        uploadedBytes = uploaded,
                                        totalBytes = total,
                                    ),
                                )
                            }
                        }
                    },
                    onStateChanged = { state, uploaded, _ ->
                        val mapped = when (state) {
                            DriveUploadState.WAITING_NETWORK ->
                                if (wifiOnly && networkChecker.isDefaultNetworkValidated() && !networkChecker.isDefaultNetworkUnmetered()) {
                                    DriveJobState.WAITING_WIFI
                                } else {
                                    DriveJobState.WAITING_NETWORK
                                }
                            else -> DriveJobState.UPLOADING
                        }
                        jobs[job.assetId]?.let { cur ->
                            if (!cur.state.isTerminal) {
                                updateJobState(cur, mapped, uploadedBytes = uploaded)
                            }
                        }
                    },
                    onVerifying = {
                        jobs[job.assetId]?.let { cur ->
                            if (!cur.state.isTerminal) {
                                updateJobState(cur, DriveJobState.VERIFYING)
                            }
                        }
                    },
                )

                send(
                    DriveSchedulerEvent.WorkerFinished(
                        assetId = job.assetId,
                        state = DriveJobState.DONE,
                        reason = null,
                        driveFileId = res.driveFileId,
                        uploadedBytes = res.uploadedBytes,
                        md5 = res.md5Checksum,
                        uploadSuccessAccount = receiptAccount,
                        uploadSuccessAt = System.currentTimeMillis(),
                    ),
                )
                return
            } catch (ce: CancellationException) {
                throw ce
            } catch (e: DriveApiException) {
                if (e.code == "needs_auth" || e.code == "needs_reauth") {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.QUEUED,
                            pauseQueueReason = "needs_reauth",
                        ),
                    )
                    return
                } else if (e.code == "storage_quota_exceeded") {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.QUEUED,
                            pauseQueueReason = "storage_quota_exceeded",
                        ),
                    )
                    return
                } else if (isNetworkError(e) || (e.statusCode != null && (e.statusCode >= 500 || e.statusCode == 429 || e.statusCode == 408))) {
                    val curUploaded = jobs[job.assetId]?.uploadedBytes ?: job.uploadedBytes
                    if (isNetworkError(e)) {
                        DriveLog.retry("worker", e.javaClass.simpleName, "eval_2s", curUploaded, job.expectedSize)
                        if (networkEvalDelayMs > 0L) delay(networkEvalDelayMs)
                        if (!networkChecker.isDefaultNetworkValidated()) {
                            awaitNetworkConstraint(job)
                            jobs[job.assetId]?.let { cur ->
                                if (!cur.state.isTerminal) updateJobState(cur, DriveJobState.UPLOADING, reason = null)
                            }
                            continue
                        }
                        if (wifiOnly && !networkChecker.isDefaultNetworkUnmetered()) {
                            awaitNetworkConstraint(job)
                            jobs[job.assetId]?.let { cur ->
                                if (!cur.state.isTerminal) updateJobState(cur, DriveJobState.UPLOADING, reason = null)
                            }
                            continue
                        }
                        val lastChange = lastNetworkChangeAtMs
                        val withinGrace = lastChange != null && (System.currentTimeMillis() - lastChange) <= networkGraceWindowMs
                        if (withinGrace) {
                            DriveLog.retry("worker", e.javaClass.simpleName, "grace_5s", curUploaded, job.expectedSize)
                            if (networkGraceRetryDelayMs > 0L) delay(networkGraceRetryDelayMs)
                            continue
                        }
                    }
                    retryCount++
                    if (retryCount > backoffSeconds.size) {
                        DriveLog.retry("worker", e.javaClass.simpleName, "failed", curUploaded, job.expectedSize)
                        send(
                            DriveSchedulerEvent.WorkerFinished(
                                assetId = job.assetId,
                                state = DriveJobState.FAILED,
                                reason = e.code,
                            ),
                        )
                        return
                    }
                    val waitSec = backoffSeconds[retryCount - 1]
                    DriveLog.retry("worker", e.javaClass.simpleName, "retry_$retryCount", curUploaded, job.expectedSize)
                    if (waitSec > 0L) delay(waitSec * 1000L)
                    continue
                } else {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.FAILED,
                            reason = e.code,
                        ),
                    )
                    return
                }
            } catch (t: Throwable) {
                val curUploaded = jobs[job.assetId]?.uploadedBytes ?: job.uploadedBytes
                if (isNetworkError(t)) {
                    DriveLog.retry("worker", t.javaClass.simpleName, "eval_2s", curUploaded, job.expectedSize)
                    if (networkEvalDelayMs > 0L) delay(networkEvalDelayMs)
                    if (!networkChecker.isDefaultNetworkValidated()) {
                        awaitNetworkConstraint(job)
                        jobs[job.assetId]?.let { cur ->
                            if (!cur.state.isTerminal) updateJobState(cur, DriveJobState.UPLOADING, reason = null)
                        }
                        continue
                    }
                    if (wifiOnly && !networkChecker.isDefaultNetworkUnmetered()) {
                        awaitNetworkConstraint(job)
                        jobs[job.assetId]?.let { cur ->
                            if (!cur.state.isTerminal) updateJobState(cur, DriveJobState.UPLOADING, reason = null)
                        }
                        continue
                    }
                    val lastChange = lastNetworkChangeAtMs
                    val withinGrace = lastChange != null && (System.currentTimeMillis() - lastChange) <= networkGraceWindowMs
                    if (withinGrace) {
                        DriveLog.retry("worker", t.javaClass.simpleName, "grace_5s", curUploaded, job.expectedSize)
                        if (networkGraceRetryDelayMs > 0L) delay(networkGraceRetryDelayMs)
                        continue
                    }
                }
                retryCount++
                if (retryCount > backoffSeconds.size) {
                    DriveLog.retry("worker", t.javaClass.simpleName, "failed", curUploaded, job.expectedSize)
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.FAILED,
                            reason = t.javaClass.simpleName,
                        ),
                    )
                    return
                }
                val waitSec = backoffSeconds[retryCount - 1]
                DriveLog.retry("worker", t.javaClass.simpleName, "retry_$retryCount", curUploaded, job.expectedSize)
                if (waitSec > 0L) delay(waitSec * 1000L)
                continue
            }
        }
    }

    /**
     * Uploads the `posts/<platform>_<postId>.json` task. The body is built on
     * the native side from drive_upload.db + transfer.db + the acked post
     * metadata, so this runs with no Flutter engine and no media file access.
     */
    private suspend fun runPostJsonWorker(job: DriveUploadJob) {
        val receiptAccount = uploadAccountKey()
        val builder = postJsonBuilder
        var retryCount = 0
        while (true) {
            try {
                awaitNetworkConstraint(job)
                val tagOnly = job.role == "post_tags"
                if (tagOnly && postTags?.enabled?.invoke() != true) {
                    send(DriveSchedulerEvent.WorkerFinished(job.assetId, DriveJobState.CANCELLED, "backup_disabled"))
                    return
                }
                val json = builder?.invoke(job.platform, job.postId)
                if (json == null) {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.SKIPPED,
                            reason = "post_meta_missing",
                        ),
                    )
                    return
                }
                val postKey = NativePostJsonBuilder.postKey(job.platform, job.postId)
                val res = apiClient.upsertPost(
                    postKey = postKey,
                    json = json,
                    fileName = NativePostJsonBuilder.postMetaFileName(job.platform, job.postId),
                    tokenProvider = tokenProvider,
                    folderCache = folderCache,
                    networkChecker = networkChecker,
                    waitForNetwork = { awaitNetworkConstraint(job) },
                    updateOnly = tagOnly,
                )
                postTags?.acknowledged(postKey, json)
                send(
                    DriveSchedulerEvent.WorkerFinished(
                        assetId = job.assetId,
                        state = DriveJobState.DONE,
                        reason = null,
                        driveFileId = res.driveFileId,
                        uploadedBytes = res.uploadedBytes,
                        md5 = res.md5Checksum,
                        uploadSuccessAccount = receiptAccount,
                        uploadSuccessAt = System.currentTimeMillis(),
                    ),
                )
                return
            } catch (ce: CancellationException) {
                throw ce
            } catch (e: DriveApiException) {
                if (e.code == "needs_auth" || e.code == "needs_reauth") {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.QUEUED,
                            pauseQueueReason = "needs_reauth",
                        ),
                    )
                    return
                }
                if (e.code == "storage_quota_exceeded") {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.QUEUED,
                            pauseQueueReason = "storage_quota_exceeded",
                        ),
                    )
                    return
                }
                if (isNetworkError(e) || (e.statusCode != null && (e.statusCode >= 500 || e.statusCode == 429))) {
                    if (networkChecker.isDefaultNetworkValidated()) {
                        jobs[job.assetId]?.let { cur ->
                            if (!cur.state.isTerminal) {
                                updateJobState(cur, DriveJobState.WAITING_NETWORK, reason = "network_unavailable")
                            }
                        }
                    }
                    awaitNetworkConstraint(job)
                    continue
                }
                if (retryCount < backoffSeconds.size) {
                    retryCount++
                    delay(backoffSeconds[retryCount - 1] * 1000L)
                    continue
                }
                send(
                    DriveSchedulerEvent.WorkerFinished(
                        assetId = job.assetId,
                        state = DriveJobState.FAILED,
                        reason = e.code,
                    ),
                )
                return
            } catch (t: Throwable) {
                if (isNetworkError(t)) {
                    if (networkChecker.isDefaultNetworkValidated()) {
                        jobs[job.assetId]?.let { cur ->
                            if (!cur.state.isTerminal) {
                                updateJobState(cur, DriveJobState.WAITING_NETWORK, reason = "network_unavailable")
                            }
                        }
                    }
                    awaitNetworkConstraint(job)
                    continue
                }
                if (retryCount >= backoffSeconds.size) {
                    send(
                        DriveSchedulerEvent.WorkerFinished(
                            assetId = job.assetId,
                            state = DriveJobState.FAILED,
                            reason = t.javaClass.simpleName,
                        ),
                    )
                    return
                }
                retryCount++
                delay(backoffSeconds[retryCount - 1] * 1000L)
            }
        }
    }

    private fun emitState(job: DriveUploadJob, totalOverride: Long? = null) {
        eventListener(
            DriveUploadProgressEvent(
                type = "job_state",
                assetId = job.assetId,
                state = job.state,
                uploadedBytes = job.uploadedBytes,
                totalBytes = totalOverride ?: job.expectedSize,
                reason = job.reason,
                driveFileId = job.driveFileId,
                pausedReason = queuePausedReason,
                kind = job.kind,
            ),
        )
    }

    /**
     * P1-4 post JSON trigger (build 110): once every file of a post is DONE,
     * queue the native `kind=post` task. Nothing here depends on a Flutter
     * engine being alive — the scheduler itself writes the JSON.
     */
    private fun maybeEnqueuePostJson(doneJob: DriveUploadJob) {
        if (doneJob.kind == DriveUploadJob.KIND_POST) return
        val siblings = jobs.values.filter {
            it.kind == DriveUploadJob.KIND_MEDIA &&
                it.postId == doneJob.postId &&
                it.platform == doneJob.platform
        }
        if (siblings.isEmpty()) return
        if (siblings.any { it.state != DriveJobState.DONE && !it.unchecked }) return
        enqueuePostJson(doneJob.platform, doneJob.postId, "complete")
    }

    private fun emitPaused(reason: String) {
        eventListener(
            DriveUploadProgressEvent(
                type = "queue_paused",
                assetId = "",
                state = DriveJobState.QUEUED,
                uploadedBytes = 0L,
                totalBytes = 0L,
                reason = reason,
                pausedReason = reason,
            ),
        )
    }

    private fun notifyIdleChanged() {
        publishNotificationSnapshot()
        onIdleChanged?.invoke(notificationSnapshot.isIdle)
    }
}

internal suspend fun driveSourceMd5(source: DriveUploadSource): String {
    val digest = java.security.MessageDigest.getInstance("MD5")
    val buffer = ByteArray(64 * 1024)
    source.openInputStream(0L).use { input ->
        while (true) {
            currentCoroutineContext().ensureActive()
            val n = input.read(buffer)
            if (n <= 0) break
            digest.update(buffer, 0, n)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}
