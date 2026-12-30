package com.james.easysave.drive

import android.util.Log
import com.james.easysave.NativeLog
import com.james.easysave.LogSanitizer
import okhttp3.HttpUrl

/**
 * Privacy-safe logger for Google Drive prototype operations.
 *
 * Security rules:
 * - Never log access tokens, refresh tokens, file names, file paths, or URL queries.
 * - Only log host, HTTP status code, byte counts, and elapsed milliseconds.
 * - Emails are masked to first char + domain (e.g., "a***@gmail.com").
 */
object DriveLog {
    private const val TAG = "EasySaveDrive"

    fun maskEmail(email: String?): String {
        if (email.isNullOrBlank()) return "none"
        val at = email.indexOf('@')
        if (at <= 0 || at >= email.length - 1) return "***"
        return "${email[0]}***${email.substring(at)}"
    }

    fun hostOf(url: HttpUrl?): String = url?.host ?: "unknown"

    fun d(message: String) {
        try {
            Log.d(TAG, LogSanitizer.scrub(message, preserveDigests = true))
        } catch (_: Throwable) {
            // Unit tests on JVM without Robolectric Log shadow
        }
        try {
            NativeLog.i(TAG, message)
        } catch (_: Throwable) {
        }
    }

    /** A line of the log that is also kept with the key events. Counts and short hashes only. */
    fun event(message: String) {
        d(message)
        try {
            NativeLog.event(TAG, message)
        } catch (_: Throwable) {
        }
    }

    /** Upload records that are gone for good, so their files are no longer counted. */
    fun jobsRemoved(count: Int, reason: String, post: String? = null) {
        if (count > 0) event("[DRIVE] jobs_removed ${post?.let { "post=${shortHash(it)} " }.orEmpty()}count=$count reason=$reason")
    }

    fun w(message: String) {
        try {
            Log.w(TAG, LogSanitizer.scrub(message, preserveDigests = true))
        } catch (_: Throwable) {
        }
        try {
            NativeLog.w(TAG, message)
        } catch (_: Throwable) {
        }
    }

    fun http(op: String, host: String, status: Int, bytes: Long, durationMs: Long) {
        d("[DRIVE] op=$op host=$host status=$status bytes=$bytes ms=$durationMs")
    }

    fun retry(op: String, errorClass: String, state: String, uploaded: Long, total: Long) {
        w("[DRIVE] op=$op error=$errorClass state=$state uploaded=$uploaded/$total")
    }

    fun bgAuthorize(hasResolution: Boolean, silentOk: Boolean, listStatus: String) {
        d("[DRIVE] bg_authorize context=service hasResolution=$hasResolution silent_ok=$silentOk list_status=$listStatus")
    }

    fun verify(assetId: String, md5Match: Boolean, bytes: Long) {
        val shortHash = shortHash(assetId)
        val matchFlag = if (md5Match) "y" else "n"
        d("[DRIVE] verify asset=$shortHash md5_match=$matchFlag bytes=$bytes")
    }

    fun enqueueRejected(reason: String) {
        w("[DRIVE] enqueue_rejected reason=$reason")
    }

    fun enqueueSummary(postId: String, files: Int, roles: List<String>, rejected: Int) {
        d("[DRIVE] enqueue post=${shortHash(postId)} files=$files roles=${roles.joinToString(",")} rejected=$rejected")
    }

    fun jobTransition(assetId: String, role: String, oldState: String, newState: String, reason: String?) {
        d("[DRIVE] job asset=${shortHash(assetId)} role=$role state=$oldState->$newState reason=${reason ?: "none"}")
    }

    fun autoEnqueue(postId: String, engine: String, files: Int, skipped: String) {
        d("[DRIVE] auto_enqueue post=${shortHash(postId)} engine=$engine files=$files skipped=$skipped")
    }

    fun autoEnqueueDetail(
        postId: String,
        jobs: Int,
        withMediaId: Int,
        withPlatform: Int,
        reason: String,
        withAck: Int = 0,
    ) {
        d("[DRIVE] auto_enqueue_detail post=${shortHash(postId)} jobs=$jobs with_media_id=$withMediaId with_platform=$withPlatform with_ack=$withAck reason=$reason")
    }

    /// Debug line for the badge-key comparison report (build 107 P2).
    /// history is the canonical key derived on the Dart/history side,
    /// db is the assetId stored in drive_upload.db.
    fun badgeKey(postId: String, history: String, db: String, match: Boolean) {
        d("[DRIVE] badge_key post=${shortHash(postId)} history=${shortHash(history)} db=${shortHash(db)} match=${if (match) "y" else "n"}")
    }

    /// P1-4 reconciliation result line.
    fun reconcile(mode: String, checked: Int, missing: Int, requeued: Int, ms: Long) {
        d("[DRIVE] reconcile mode=$mode checked=$checked missing=$missing requeued=$requeued ms=$ms")
    }

    /** Missing backups that left the queue because their file or post was deleted. */
    fun missingHidden(count: Int) = event("[DRIVE] missing_hidden count=$count reason=post_deleted")

    /// build 110: full two-way baseline result line. `drive_listed` is what the
    /// Drive listing returned, `adopted` are Drive-only files re-registered as
    /// done locally, `orphan` are Drive files with no local history row.
    /// build 111 appends the orphan split: no_post (the post is not in the
    /// history catalog), no_item (known post, missing item/role) and
    /// bad_asset_id (asset could not be resolved at all).
    fun reconcileBaseline(
        localChecked: Int,
        driveListed: Int,
        adopted: Int,
        orphan: Int,
        missing: Int,
        requeued: Int,
        ms: Long,
        orphanNoPost: Int = 0,
        orphanNoItem: Int = 0,
        orphanBadAssetId: Int = 0,
    ) {
        d(
            "[DRIVE] reconcile mode=baseline local_checked=$localChecked " +
                "drive_listed=$driveListed adopted=$adopted orphan=$orphan " +
                "missing=$missing requeued=$requeued ms=$ms " +
                "orphan_no_post=$orphanNoPost orphan_no_item=$orphanNoItem " +
                "orphan_bad_asset_id=$orphanBadAssetId",
        )
    }

    /// One line per changed Drive file so a stuck reconcile shows exactly which
    /// change was dropped. [fileKey] is the assetId when known (so the line can
    /// be matched with `[DRIVE] job asset=…`), otherwise the raw Drive file id.
    fun change(fileKey: String, removed: Boolean, trashed: Boolean, known: Boolean, action: String) {
        d(
            "[DRIVE] change file=${shortHash(fileKey)} " +
                "removed=${if (removed) "y" else "n"} " +
                "trashed=${if (trashed) "y" else "n"} " +
                "known=${if (known) "y" else "n"} action=$action",
        )
    }

    /// build 110: a `posts/<platform>_<postId>.json` task was queued natively.
    fun postEnqueue(postKey: String, files: Int, reason: String) {
        d("[DRIVE] post_enqueue post=${shortHash(postKey)} files=$files reason=$reason")
    }

    /// Badge latency probe (build 110): the coordinator logs native emit time and
    /// its own receive time in one line so a slow badge shows which hop lost time.
    fun badgeEvent(assetId: String, state: String, nativeMs: Long, dartRecvMs: Long) {
        d("[DRIVE] badge_event asset=${shortHash(assetId)} state=$state native_ms=$nativeMs dart_recv_ms=$dartRecvMs")
    }

    /// P1-4 one-time backfill of post JSON for posts that already had ≥1 backed file.
    fun backfill(posts: Int) {
        d("[DRIVE] backfill posts=$posts")
    }

    /// v1.15 P2-1 catalog sync summary line.
    fun catalogSync(mode: String, posts: Int, fetched: Int, cached: Int, media: Int, ms: Long) {
        d("[DRIVE] catalog_sync mode=$mode posts=$posts fetched=$fetched cached=$cached media=$media ms=$ms")
    }

    fun shortHash(value: String): String = LogSanitizer.shortHash(value)
}
