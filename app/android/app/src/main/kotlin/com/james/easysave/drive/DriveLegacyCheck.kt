package com.james.easysave.drive

import android.os.Process
import java.security.MessageDigest
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withContext

/**
 * Compares old backups that have no proof of their upload with the MD5 of their
 * Drive file ([DriveUploadJob.needsCheck], build 223). Until then they may not
 * be released. A file that differs is only marked: nothing is uploaded, deleted
 * or released, and Drive is not asked.
 *
 * One file at a time on a thread of the lowest priority, photos before videos,
 * out of the way of transfers. Every outcome is stored at once, so an
 * interrupted check goes on with the rest.
 */
class DriveLegacyCheck(
    private val store: DriveUploadStore,
    private val sink: ReconcileJobSink,
    private val resolve: (mediaId: String) -> ResolvedDriveSource?,
    /** Why it has to wait now (`battery`, `transfer`), or null. */
    private val pause: () -> String?,
    private val onSettled: () -> Unit = {},
    private val wait: suspend (reason: String) -> Unit = { delay(if (it == "battery") 60_000 else 5_000) },
    private val dispatcher: CoroutineDispatcher = background,
) {
    companion object {
        private const val STEP = 4L * 1024 * 1024
        private val running = Mutex()

        /** Files left and what the check is doing; null when it does not run. */
        @Volatile
        var status: Pair<Int, String>? = null
            private set

        private val background: CoroutineDispatcher by lazy {
            ThreadPoolExecutor(1, 1, 30, TimeUnit.SECONDS, LinkedBlockingQueue()) { work ->
                Thread({
                    Process.setThreadPriority(Process.THREAD_PRIORITY_LOWEST)
                    work.run()
                }, "drive-legacy-check")
            }.apply { allowCoreThreadTimeOut(true) }.asCoroutineDispatcher()
        }

        /** The marked files that are on this phone, photos first. */
        fun waiting(jobs: List<DriveUploadJob>, present: (mediaId: String) -> Boolean): List<DriveUploadJob> =
            jobs.filter { it.needsCheck && it.state == DriveJobState.DONE && present(it.mediaId) }
                .sortedBy { it.mimeType.startsWith("video/") }
    }

    private var readBytes = 0L

    /** Returns false when nothing was waiting, or another check runs already. */
    suspend fun run(): Boolean {
        if (!running.tryLock()) return false
        try {
            return withContext(dispatcher) { check() }
        } finally {
            status = null
            running.unlock()
        }
    }

    private suspend fun check(): Boolean {
        val all = store.getAllJobs()
        val waiting = waiting(all) { resolve(it) != null }
        var changed = settleGoneSidecars(all)
        if (waiting.isEmpty()) {
            if (changed) onSettled()
            return changed
        }
        val start = System.currentTimeMillis()
        DriveLog.event("[DRIVE] legacy_check start total=${waiting.size}")
        var same = 0
        var differs = 0
        var failed = 0
        for ((done, job) in waiting.withIndex()) {
            val left = waiting.size - done
            status = left to "running"
            awaitTurn(left)
            val outcome = try {
                compare(job, left)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
            if (outcome == null) {
                // Not readable, gone meanwhile, or Drive has no MD5: it stays marked.
                failed++
                continue
            }
            sink.settleLegacy(outcome.first, outcome.second)
            if (outcome.second == null) {
                same++
            } else {
                differs++
            }
        }
        changed = changed || same + differs > 0
        DriveLog.event(
            "[DRIVE] legacy_check done checked=${same + differs} same=$same differs=$differs failed=$failed " +
                "left=$failed read_mb=${readBytes / (1024 * 1024)} ms=${System.currentTimeMillis() - start}",
        )
        if (changed) onSettled()
        return true
    }

    /**
     * A source information file that is no longer on the phone cannot be compared,
     * and nothing of it would be released. It must not hold back its photo
     * forever. Only when the photo itself can be read, so missing access to the
     * album is not taken for a missing file.
     */
    private fun settleGoneSidecars(all: List<DriveUploadJob>): Boolean {
        val byAsset = all.associateBy { it.assetId }
        var changed = false
        for (job in all) {
            if (!job.needsCheck || job.role != "xmp" || job.state != DriveJobState.DONE) continue
            if (resolve(job.mediaId) != null) continue
            val main = byAsset[job.assetId.removeSuffix("xmp") + "main"] ?: continue
            if (resolve(main.mediaId) == null) continue
            sink.settleLegacy(job, null)
            changed = true
        }
        return changed
    }

    private suspend fun awaitTurn(left: Int) {
        var logged: String? = null
        while (true) {
            val reason = pause() ?: break
            if (reason != logged) DriveLog.d("[DRIVE] legacy_check paused=$reason")
            logged = reason
            status = left to reason
            wait(reason)
        }
        status = left to "running"
    }

    /** The job as Drive has the file, and why the local one differs; null when that is not known. */
    private suspend fun compare(job: DriveUploadJob, left: Int): Pair<DriveUploadJob, String?>? {
        val remote = job.driveFileId?.let(store::getRemoteMediaCache)?.takeIf { !it.trashed }
        val md5 = (remote?.md5 ?: job.md5)?.takeIf { it.isNotBlank() } ?: return null
        val cloud = job.copy(md5 = md5, expectedSize = remote?.size?.takeIf { it > 0 } ?: job.expectedSize)
        val local = resolve(job.mediaId) ?: return null
        if (cloud.expectedSize > 0 && local.size != cloud.expectedSize) {
            val reason = if (local.size < cloud.expectedSize) DriveUploadJob.LOCAL_SMALLER else DriveUploadJob.LOCAL_LARGER
            return cloud to reason.takeUnless { sameAsBackup(local.source, local.size, md5, cloud.expectedSize, store) }
        }
        val known = local.modifiedAt?.let { store.localMd5(job.mediaId, local.size, it) }
        val value = known ?: read(local.source, left).also { read ->
            local.modifiedAt?.let { store.putLocalMd5(job.mediaId, local.size, it, read) }
        }
        return cloud to DriveUploadJob.LOCAL_MD5.takeIf { !value.equals(md5, ignoreCase = true) }
    }

    /** Like [driveSourceMd5], with a break after every [STEP]. */
    private suspend fun read(source: DriveUploadSource, left: Int): String {
        val digest = MessageDigest.getInstance("MD5")
        val buffer = ByteArray(64 * 1024)
        var sinceBreak = 0L
        source.openInputStream(0L).use { input ->
            while (true) {
                currentCoroutineContext().ensureActive()
                val n = input.read(buffer)
                if (n <= 0) break
                digest.update(buffer, 0, n)
                readBytes += n
                sinceBreak += n
                if (sinceBreak >= STEP) {
                    sinceBreak = 0L
                    delay(20)
                    awaitTurn(left)
                }
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}
