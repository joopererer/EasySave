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
    data object Restore : DriveSchedulerEvent
    data class NetworkChanged(val isAvailable: Boolean) : DriveSchedulerEvent
    data class WorkerFinished(
        val assetId: String,
        val state: DriveJobState,
        val reason: String? = null,
        val driveFileId: String? = null,
        val uploadedBytes: Long = 0L,
    ) : DriveSchedulerEvent
}

data class DriveUploadProgressEvent(
    val type: String, // job_state | job_progress | snapshot
    val assetId: String,
    val state: DriveJobState,
    val uploadedBytes: Long,
    val totalBytes: Long,
    val reason: String? = null,
    val driveFileId: String? = null,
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
    private val backoffSeconds: List<Long> = DriveApiClient.DEFAULT_BACKOFF_SECONDS,
) {
    companion object {
        val ALLOWED_PLATFORMS = setOf("xhs", "instagram", "x", "tiktok")
    }

    val jobs = ConcurrentHashMap<String, DriveUploadJob>()
    private val actorChannel = Channel<DriveSchedulerEvent>(Channel.UNLIMITED)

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

    fun enqueue(rawJobs: List<DriveUploadJob>): Int {
        val valid = mutableListOf<DriveUploadJob>()
        for (job in rawJobs) {
            if (job.platform !in ALLOWED_PLATFORMS) {
                DriveLog.enqueueRejected("no_platform")
                continue
            }
            valid.add(job)
        }
        if (valid.isNotEmpty()) {
            send(DriveSchedulerEvent.Enqueue(valid))
        }
        return valid.size
    }

    fun cancel(assetId: String) = send(DriveSchedulerEvent.Cancel(assetId))

    fun retry(assetId: String) = send(DriveSchedulerEvent.Retry(assetId))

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

    private fun processEvent(event: DriveSchedulerEvent) {
        when (event) {
            is DriveSchedulerEvent.Restore -> {
                val stored = jobStore.getAllJobs()
                for (j in stored) {
                    val restored = if (!j.state.isTerminal && j.state != DriveJobState.QUEUED) {
                        j.copy(state = DriveJobState.QUEUED, reason = null, updatedAt = System.currentTimeMillis()).also {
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
                val cancelled = cur.copy(
                    state = DriveJobState.FAILED,
                    reason = "cancelled",
                    updatedAt = System.currentTimeMillis(),
                )
                jobs[cancelled.assetId] = cancelled
                jobStore.upsertJob(cancelled)
                emitState(cancelled)
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.Retry -> {
                val cur = jobs[event.assetId] ?: jobStore.getJob(event.assetId) ?: return
                if (cur.state != DriveJobState.FAILED && cur.state != DriveJobState.SKIPPED) return
                val requeued = cur.copy(
                    state = DriveJobState.QUEUED,
                    reason = null,
                    updatedAt = System.currentTimeMillis(),
                )
                jobs[requeued.assetId] = requeued
                jobStore.upsertJob(requeued)
                emitState(requeued)
                dispatchNextIfIdle()
            }
            is DriveSchedulerEvent.NetworkChanged -> {
                if (event.isAvailable) {
                    networkWaiter?.complete(Unit)
                    networkWaiter = null
                }
            }
            is DriveSchedulerEvent.WorkerFinished -> {
                if (activeAssetId == event.assetId) {
                    activeAssetId = null
                    activeCoroutineJob = null
                }
                val cur = jobs[event.assetId]
                if (cur != null && cur.reason != "cancelled") {
                    val updated = cur.copy(
                        state = event.state,
                        reason = event.reason,
                        driveFileId = event.driveFileId ?: cur.driveFileId,
                        uploadedBytes = if (event.uploadedBytes > 0) event.uploadedBytes else cur.uploadedBytes,
                        updatedAt = System.currentTimeMillis(),
                    )
                    jobs[updated.assetId] = updated
                    jobStore.upsertJob(updated)
                    emitState(updated)
                }
                dispatchNextIfIdle()
            }
        }
    }

    private fun dispatchNextIfIdle() {
        if (activeAssetId != null) return
        val next = jobs.values
            .filter { it.state == DriveJobState.QUEUED }
            .sortedBy { it.updatedAt }
            .firstOrNull() ?: return

        activeAssetId = next.assetId
        val uploading = next.copy(state = DriveJobState.UPLOADING, reason = null, updatedAt = System.currentTimeMillis())
        jobs[uploading.assetId] = uploading
        jobStore.upsertJob(uploading)
        emitState(uploading)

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

            // Dedup check by appProperties.assetId (trashed=false)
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
                    if (!networkChecker.isDefaultNetworkValidated()) {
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
                onStateChanged = { state, uploaded, total ->
                    val mapped = when (state) {
                        DriveUploadState.WAITING_NETWORK -> DriveJobState.WAITING_NETWORK
                        else -> DriveJobState.UPLOADING
                    }
                    jobs[job.assetId]?.let { cur ->
                        val updated = cur.copy(
                            state = mapped,
                            uploadedBytes = uploaded,
                            updatedAt = System.currentTimeMillis(),
                        )
                        jobs[job.assetId] = updated
                        jobStore.upsertJob(updated)
                        emitState(updated, total)
                    }
                },
                onVerifying = {
                    jobs[job.assetId]?.let { cur ->
                        val updated = cur.copy(
                            state = DriveJobState.VERIFYING,
                            updatedAt = System.currentTimeMillis(),
                        )
                        jobs[job.assetId] = updated
                        jobStore.upsertJob(updated)
                        emitState(updated)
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
            send(
                DriveSchedulerEvent.WorkerFinished(
                    assetId = job.assetId,
                    state = DriveJobState.FAILED,
                    reason = e.code,
                ),
            )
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
            ),
        )
    }
}

