package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

data class ResolvedDriveSource(
    val source: DriveUploadSource,
    val size: Long,
    val mimeType: String,
    val fileName: String,
)

sealed interface DriveSchedulerEvent {
    data class Enqueue(val jobs: List<DriveUploadJob>) : DriveSchedulerEvent
    data class Cancel(val assetId: String) : DriveSchedulerEvent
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
    ) : DriveSchedulerEvent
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
) {
    companion object {
        val ALLOWED_PLATFORMS = setOf("xhs", "instagram", "x", "tiktok")
    }

    val jobs = ConcurrentHashMap<String, DriveUploadJob>()
    private val actorChannel = Channel<DriveSchedulerEvent>(Channel.UNLIMITED)

    @Volatile
    var wifiOnly: Boolean = initialWifiOnly
        private set

    @Volatile
    var queuePausedReason: String? = null
        private set

    private var activeAssetId: String? = null
    private var activeCoroutineJob: Job? = null
    private var networkWaiter: CompletableDeferred<Unit>? = null
    private var lastOrderTs: Long = 0L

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
                } catch (_: Throwable) {
                }
            }
        }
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
                it.state == DriveJobState.VERIFYING
        }
    }

    fun enqueue(rawJobs: List<DriveUploadJob>): Int {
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
            DriveLog.enqueueSummary(postId, roles.size, roles.distinct(), rejected)
        }
        if (valid.isNotEmpty()) {
            send(DriveSchedulerEvent.Enqueue(valid))
        }
        return valid.size
    }

    fun cancel(assetId: String) = send(DriveSchedulerEvent.Cancel(assetId))
    fun retry(assetId: String) = send(DriveSchedulerEvent.Retry(assetId))
    fun retryAllFailed() = send(DriveSchedulerEvent.RetryAllFailed)
    fun clearCompleted() = send(DriveSchedulerEvent.ClearCompleted)
    fun clearAll() = send(DriveSchedulerEvent.ClearAll)
    fun setWifiOnly(enabled: Boolean) = send(DriveSchedulerEvent.SetWifiOnly(enabled))
    fun pauseQueue(reason: String) = send(DriveSchedulerEvent.PauseQueue(reason))
    fun resumeQueue() = send(DriveSchedulerEvent.ResumeQueue)
    fun restoreFromStore() = send(DriveSchedulerEvent.Restore)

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

    private fun updateJobState(
        cur: DriveUploadJob,
        newState: DriveJobState,
        reason: String? = cur.reason,
        driveFileId: String? = cur.driveFileId,
        uploadedBytes: Long = cur.uploadedBytes,
        updatedAt: Long = System.currentTimeMillis(),
    ): DriveUploadJob {
        if (cur.state != newState || cur.reason != reason) {
            DriveLog.jobTransition(cur.assetId, cur.role, cur.state.value, newState.value, reason)
        }
        val next = cur.copy(
            state = newState,
            reason = reason,
            driveFileId = driveFileId,
            uploadedBytes = uploadedBytes,
            updatedAt = updatedAt,
        )
        jobs[next.assetId] = next
        jobStore.upsertJob(next)
        emitState(next)
        return next
    }

    private fun processEvent(event: DriveSchedulerEvent) {
        when (event) {
            is DriveSchedulerEvent.Restore -> {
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
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.Enqueue -> {
                for (j in event.jobs) {
                    val existing = jobs[j.assetId] ?: jobStore.getJob(j.assetId)
                    if (existing != null && !existing.state.isTerminal) {
                        continue
                    }
                    val queued = j.copy(
                        state = DriveJobState.QUEUED,
                        reason = null,
                        updatedAt = nextOrderTs(),
                    )
                    DriveLog.jobTransition(queued.assetId, queued.role, "none", queued.state.value, null)
                    jobs[queued.assetId] = queued
                    jobStore.upsertJob(queued)
                    emitState(queued)
                }
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.Cancel -> {
                val cur = jobs[event.assetId] ?: return
                if (cur.state.isTerminal) return
                if (activeAssetId == event.assetId) {
                    activeCoroutineJob?.cancel()
                    activeCoroutineJob = null
                    activeAssetId = null
                }
                updateJobState(cur, DriveJobState.FAILED, reason = "cancelled")
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.Retry -> {
                val cur = jobs[event.assetId] ?: jobStore.getJob(event.assetId) ?: return
                if (cur.state != DriveJobState.FAILED && cur.state != DriveJobState.SKIPPED) return
                if (queuePausedReason == "storage_quota_exceeded" || queuePausedReason == "needs_reauth") {
                    queuePausedReason = null
                }
                updateJobState(cur, DriveJobState.QUEUED, reason = null, updatedAt = nextOrderTs())
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.RetryAllFailed -> {
                if (queuePausedReason == "storage_quota_exceeded") {
                    queuePausedReason = null
                }
                for (cur in jobs.values.toList()) {
                    if (cur.state == DriveJobState.FAILED || cur.state == DriveJobState.SKIPPED) {
                        updateJobState(cur, DriveJobState.QUEUED, reason = null, updatedAt = nextOrderTs())
                    }
                }
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.ClearCompleted -> {
                jobStore.clearCompletedJobs()
                val toRemove = jobs.values.filter {
                    it.state == DriveJobState.DONE || it.state == DriveJobState.SKIPPED
                }.map { it.assetId }
                toRemove.forEach { jobs.remove(it) }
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
                jobs.clear()
                jobStore.clearAllJobs()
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
                queuePausedReason = event.reason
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
                emitPaused(event.reason)
                notifyIdleChanged()
            }
            is DriveSchedulerEvent.ResumeQueue -> {
                queuePausedReason = null
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.NetworkChanged -> {
                val canProceed = if (wifiOnly) {
                    networkChecker.isDefaultNetworkUnmetered()
                } else {
                    networkChecker.isDefaultNetworkValidated()
                }
                if (canProceed) {
                    for (cur in jobs.values.toList()) {
                        if (cur.state == DriveJobState.WAITING_NETWORK || cur.state == DriveJobState.WAITING_WIFI) {
                            updateJobState(cur, DriveJobState.QUEUED, reason = null, updatedAt = nextOrderTs())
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
                    queuePausedReason = event.pauseQueueReason
                    jobs[event.assetId]?.let { cur ->
                        updateJobState(cur, DriveJobState.QUEUED, reason = event.pauseQueueReason)
                    }
                    emitPaused(event.pauseQueueReason)
                    notifyIdleChanged()
                    return
                }
                val cur = jobs[event.assetId]
                if (cur != null && cur.reason != "cancelled") {
                    updateJobState(
                        cur = cur,
                        newState = event.state,
                        reason = event.reason,
                        driveFileId = event.driveFileId ?: cur.driveFileId,
                        uploadedBytes = if (event.uploadedBytes > 0) event.uploadedBytes else cur.uploadedBytes,
                    )
                }
                dispatchNextIfIdle()
            }
        }
    }

    private fun dispatchNextIfIdle() {
        if (activeAssetId != null) return
        if (queuePausedReason != null) {
            notifyIdleChanged()
            return
        }
        val next = jobs.values
            .filter { it.state == DriveJobState.QUEUED }
            .sortedBy { it.updatedAt }
            .firstOrNull()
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

    private suspend fun runWorker(job: DriveUploadJob) {
        try {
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

            val existing = apiClient.findByAssetId(job.assetId, tokenProvider)
            if (existing != null && existing.size == resolved.size) {
                send(
                    DriveSchedulerEvent.WorkerFinished(
                        assetId = job.assetId,
                        state = DriveJobState.DONE,
                        reason = "existing",
                        driveFileId = existing.id,
                        uploadedBytes = resolved.size,
                    ),
                )
                return
            }

            val ym = SimpleDateFormat("yyyy-MM", Locale.US).format(Date(job.downloadedAt))
            val folderId = if (existing == null) {
                apiClient.ensureMediaFolderPath(
                    platform = job.platform,
                    yearMonth = ym,
                    tokenProvider = tokenProvider,
                    folderCache = folderCache,
                    verifyCached = true,
                )
            } else {
                job.folderId ?: ""
            }

            val props = DriveApiClient.buildMediaAppProperties(
                platform = job.platform,
                postId = job.postId,
                itemIndex = job.itemIndex,
                role = job.role,
            )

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
                existingFileId = existing?.id,
                initialSessionUri = job.sessionUri,
                folderRecovery = if (existing == null) {
                    {
                        folderCache.clearAllFolders()
                        apiClient.ensureMediaFolderPath(
                            platform = job.platform,
                            yearMonth = ym,
                            tokenProvider = tokenProvider,
                            folderCache = folderCache,
                            verifyCached = true,
                        )
                    }
                } else {
                    null
                },
                networkChecker = networkChecker,
                waitForNetwork = {
                    val ok = if (wifiOnly) {
                        networkChecker.isDefaultNetworkUnmetered()
                    } else {
                        networkChecker.isDefaultNetworkValidated()
                    }
                    if (!ok) {
                        val deferred = CompletableDeferred<Unit>()
                        networkWaiter = deferred
                        deferred.await()
                    }
                },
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
                        val updated = cur.copy(
                            uploadedBytes = uploaded,
                            expectedSize = total,
                            updatedAt = System.currentTimeMillis(),
                        )
                        jobs[job.assetId] = updated
                        jobStore.upsertJob(updated)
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
                        updateJobState(cur, mapped, uploadedBytes = uploaded)
                    }
                },
                onVerifying = {
                    jobs[job.assetId]?.let { cur ->
                        updateJobState(cur, DriveJobState.VERIFYING)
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
                ),
            )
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
            } else if (e.code == "storage_quota_exceeded") {
                send(
                    DriveSchedulerEvent.WorkerFinished(
                        assetId = job.assetId,
                        state = DriveJobState.QUEUED,
                        pauseQueueReason = "storage_quota_exceeded",
                    ),
                )
            } else {
                send(
                    DriveSchedulerEvent.WorkerFinished(
                        assetId = job.assetId,
                        state = DriveJobState.FAILED,
                        reason = e.code,
                    ),
                )
            }
        } catch (t: Throwable) {
            DriveLog.retry("worker", t.javaClass.simpleName, "failed", job.uploadedBytes, job.expectedSize)
            send(
                DriveSchedulerEvent.WorkerFinished(
                    assetId = job.assetId,
                    state = DriveJobState.FAILED,
                    reason = t.javaClass.simpleName,
                ),
            )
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
            ),
        )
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
        onIdleChanged?.invoke(isIdle())
    }
}
