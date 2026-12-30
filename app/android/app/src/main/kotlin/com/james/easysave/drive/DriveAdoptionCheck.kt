package com.james.easysave.drive

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex

/**
 * Compares files on the phone with records that came back from Drive (after a
 * reinstall, or when the local record was lost). Until then such a record is
 * [DriveUploadJob.unchecked]: neither backed up nor releasable.
 *
 * One file at a time, photos before videos. Every outcome is stored at once,
 * so an interrupted check goes on with the rest.
 */
class DriveAdoptionCheck(
    private val store: DriveUploadStore,
    private val sink: ReconcileJobSink,
    private val resolve: (mediaId: String) -> ResolvedDriveSource?,
    /** Low and not charging. */
    private val batteryLow: () -> Boolean,
    private val waitForBattery: suspend () -> Unit = { delay(60_000) },
    private val md5Of: suspend (DriveUploadSource) -> String = ::driveSourceMd5,
) {
    companion object {
        private val running = Mutex()
    }

    /** Returns false when nothing was waiting, or another check runs already. */
    suspend fun run(): Boolean {
        if (!running.tryLock()) return false
        try {
            val all = store.getAllJobs()
            val recognised = recognise(all)
            val waiting = all.filter { it.unchecked && !it.awaitsCopy }
                .sortedBy { it.mimeType.startsWith("video/") }
            if (waiting.isEmpty()) return recognised > 0
            val start = System.currentTimeMillis()
            var same = 0
            var differs = 0
            var read = 0
            var failed = 0
            for (job in waiting) {
                var paused = false
                while (batteryLow()) {
                    if (!paused) DriveLog.d("[DRIVE] adoption_check paused=battery")
                    paused = true
                    waitForBattery()
                }
                val local = resolve(job.mediaId)
                if (local == null) {
                    // Gone from the phone since: only the Drive file is left, nothing to compare.
                    sink.settleCheck(job, null)
                    same++
                    continue
                }
                val bySize = job.comparedBySize(local.size)
                val reason = if (bySize.differs) {
                    bySize.reason.takeUnless { sameAsBackup(local.source, local.size, job.md5, job.expectedSize, store) }
                } else {
                    val known = local.modifiedAt?.let { store.localMd5(job.mediaId, local.size, it) }
                    val md5 = known ?: try {
                        md5Of(local.source).also { value ->
                            read++
                            local.modifiedAt?.let { store.putLocalMd5(job.mediaId, local.size, it, value) }
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        failed++
                        continue
                    }
                    DriveUploadJob.LOCAL_MD5.takeIf { !md5.equals(job.md5, ignoreCase = true) }
                }
                sink.settleCheck(job, reason)
                if (reason == null) same++ else differs++
            }
            DriveLog.d(
                "[DRIVE] adoption_check total=${waiting.size} same=$same differs=$differs " +
                    "read=$read failed=$failed ms=${System.currentTimeMillis() - start}",
            )
            return true
        } finally {
            running.unlock()
        }
    }

    /** Files marked as larger than their backup that only got source information of this app. */
    private fun recognise(jobs: List<DriveUploadJob>): Int {
        val larger = jobs.filter { it.differs && it.reason == DriveUploadJob.LOCAL_LARGER }
        var same = 0
        for (job in larger) {
            val local = resolve(job.mediaId) ?: continue
            if (!sameAsBackup(local.source, local.size, job.md5, job.expectedSize, store)) continue
            sink.settleCheck(job, null)
            same++
        }
        if (same > 0) DriveLog.d("[DRIVE] adoption_check recognised=$same of=${larger.size}")
        return same
    }
}

/**
 * A record from Drive for a file of [localSize] bytes. Another size is another
 * file; the same size still needs the MD5, unless Drive has none.
 */
internal fun DriveUploadJob.comparedBySize(localSize: Long): DriveUploadJob = when {
    expectedSize > 0 && localSize != expectedSize -> copy(
        state = DriveJobState.SKIPPED,
        reason = if (localSize < expectedSize) DriveUploadJob.LOCAL_SMALLER else DriveUploadJob.LOCAL_LARGER,
        queueHidden = false,
    )
    md5.isNullOrBlank() -> this
    else -> copy(state = DriveJobState.SKIPPED, reason = DriveUploadJob.PENDING_CHECK, queueHidden = true)
}

internal fun DriveUploadJob.settled(reason: String?): DriveUploadJob = if (reason == null) {
    copy(state = DriveJobState.DONE, reason = "adopted", queueHidden = true, needsCheck = false)
} else {
    copy(state = DriveJobState.SKIPPED, reason = reason, queueHidden = false, needsCheck = false)
}
