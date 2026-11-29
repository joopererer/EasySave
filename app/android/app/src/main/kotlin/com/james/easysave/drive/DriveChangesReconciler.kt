package com.james.easysave.drive

import android.content.SharedPreferences

/** Result of one reconciliation pass (for the channel + the [DRIVE] reconcile log). */
data class ReconcileResult(
    val mode: String,
    val checked: Int,
    val missing: Int,
    val requeued: Int,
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
    ): DriveUploadJob?

    fun kick()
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
 * - A file that is DELETED / TRASHED / size-mismatched on Drive becomes
 *   missing (keep assetId, clear driveFileId). Auto-backup re-queues it only
 *   when the local file is still present; otherwise it is only marked so the
 *   UI shows "云端缺失" and offers "重新备份".
 *
 * Runs on the native side next to [DriveUploadScheduler] and obeys the same
 * network policy. First pass (or when the page token is invalid) is a full
 * baseline (files.list). Afterwards only changes.list is used.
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
) {
    companion object {
        const val PREF_START_PAGE_TOKEN = "drive_reconcile_start_page_token"
        const val PREF_LAST_MS = "drive_reconcile_last_ms"
        const val MIN_INTERVAL_MS = 6L * 3600L * 1000L
    }

    /**
     * Runs one reconciliation pass. [force] bypasses the 6-hour throttle
     * (manual "立即检查" on the cloud-backup page).
     */
    suspend fun reconcile(force: Boolean = false): ReconcileResult {
        val start = nowMs()
        val last = prefs.getLong(PREF_LAST_MS, 0L)
        if (!force && last > 0L && start - last < MIN_INTERVAL_MS) {
            return ReconcileResult(mode = "skipped", checked = 0, missing = 0, requeued = 0)
        }
        val token = prefs.getString(PREF_START_PAGE_TOKEN)
        val result = if (token.isNullOrBlank()) {
            runBaseline(start)
        } else {
            try {
                runChanges(token, start)
            } catch (_: DriveApiException) {
                // Invalid / expired page token -> re-establish a full baseline.
                runBaseline(start)
            }
        }
        prefs.putLong(PREF_LAST_MS, nowMs())
        return result
    }

    private suspend fun runBaseline(start: Long): ReconcileResult {
        val remote = api.listMediaFilesBaseline(tokenProvider)
        val remoteByKey = remote.associateBy { it.assetId }
        val jobs = jobStore.getAllJobs().filter {
            it.state == DriveJobState.DONE || it.state == DriveJobState.SKIPPED
        }
        val missing = jobs.filter { job ->
            val r = remoteByKey[job.assetId]
            r == null || r.trashed || (job.expectedSize > 0 && r.size > 0 && r.size != job.expectedSize)
        }
        val requeued = processMissing(missing)
        val newToken = api.getStartPageToken(tokenProvider)
        if (!newToken.isNullOrBlank()) {
            prefs.putString(PREF_START_PAGE_TOKEN, newToken)
        }
        val ms = nowMs() - start
        DriveLog.reconcile("baseline", jobs.size, missing.size, requeued, ms)
        return ReconcileResult("baseline", jobs.size, missing.size, requeued)
    }

    private suspend fun runChanges(pageToken: String, start: Long): ReconcileResult {
        val page = api.listChanges(pageToken, tokenProvider)
        val changedByKey = page.files.associateBy { it.assetId }
        val jobs = jobStore.getAllJobs().filter {
            it.state == DriveJobState.DONE || it.state == DriveJobState.SKIPPED ||
                it.state == DriveJobState.CLOUD_MISSING
        }
        val missing = jobs.filter { job ->
            val r = changedByKey[job.assetId] ?: return@filter false // unchanged -> keep state
            r.trashed || (job.expectedSize > 0 && r.size != job.expectedSize)
        }
        val requeued = processMissing(missing)
        val newToken = page.newStartPageToken
        if (!newToken.isNullOrBlank()) {
            prefs.putString(PREF_START_PAGE_TOKEN, newToken)
        }
        val ms = nowMs() - start
        DriveLog.reconcile("changes", jobs.size, missing.size, requeued, ms)
        return ReconcileResult("changes", jobs.size, missing.size, requeued)
    }

    private fun processMissing(missing: List<DriveUploadJob>): Int {
        var requeued = 0
        val auto = autoBackup()
        for (job in missing) {
            val localPresent = try {
                mediaResolver(job.mediaId) != null
            } catch (_: Throwable) {
                false
            }
            if (job.state == DriveJobState.CLOUD_MISSING && !auto) continue
            if (auto && localPresent) {
                // 本机有 + 云端缺失 + 自动备份 -> 自动补传（排在媒体文件之后）
                scheduler.markJobState(
                    job.assetId,
                    DriveJobState.QUEUED,
                    reason = null,
                    driveFileId = null,
                )
                requeued++
            } else {
                // 只标记：保留 assetId，清空 driveFileId（本机不在时也仅标记）
                scheduler.markJobState(
                    job.assetId,
                    DriveJobState.CLOUD_MISSING,
                    reason = "cloud_missing",
                    driveFileId = null,
                )
            }
        }
        if (requeued > 0) scheduler.kick()
        return requeued
    }
}
