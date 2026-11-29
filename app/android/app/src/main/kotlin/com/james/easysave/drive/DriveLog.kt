package com.james.easysave.drive

import android.util.Log
import com.james.easysave.NativeLog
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
            Log.d(TAG, message)
        } catch (_: Throwable) {
            // Unit tests on JVM without Robolectric Log shadow
        }
        try {
            NativeLog.i(TAG, message)
        } catch (_: Throwable) {
        }
    }

    fun w(message: String) {
        try {
            Log.w(TAG, message)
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
        d("[DRIVE] badge_key post=${shortHash(postId)} history=$history db=$db match=${if (match) "y" else "n"}")
    }

    /// P1-4 reconciliation result line.
    fun reconcile(mode: String, checked: Int, missing: Int, requeued: Int, ms: Long) {
        d("[DRIVE] reconcile mode=$mode checked=$checked missing=$missing requeued=$requeued ms=$ms")
    }

    /// P1-4 one-time backfill of post JSON for posts that already had ≥1 backed file.
    fun backfill(posts: Int) {
        d("[DRIVE] backfill posts=$posts")
    }

    fun shortHash(value: String): String {        val md = java.security.MessageDigest.getInstance("SHA-256")
        val bytes = md.digest(value.toByteArray(Charsets.UTF_8))
        return bytes.take(4).joinToString("") { "%02x".format(it) }
    }
}

