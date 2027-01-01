package com.james.easysave.drive

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** A file on the phone that a check found different from its backup. */
internal data class DriveMismatch(
    val assetId: String,
    val driveFileId: String,
    val postKey: String,
    val type: String,
    val reason: String,
    /** When the file was changed, compared with the upload; `cached` when it was not read this time. */
    val time: String,
    /** Whether source information was added later; `cached` as well. */
    val source: String,
) {
    companion object {
        fun of(raw: Any?): DriveMismatch? {
            val map = raw as? Map<*, *> ?: return null
            fun text(key: String) = (map[key] as? String).orEmpty()
            return DriveMismatch(
                text("assetId"), text("driveFileId"), text("postKey"), text("type"),
                text("reason"), text("time"), text("source"),
            ).takeIf { it.assetId.isNotEmpty() }
        }
    }
}

/**
 * The order of the lines: one for each reason, the rarest reason first, so that
 * a common reason cannot hide the others. New files fill what is left first.
 */
private fun mismatchOrder(
    seen: List<Pair<DriveMismatch, Pair<Long, Boolean>>>,
): List<Pair<DriveMismatch, Pair<Long, Boolean>>> {
    val newFirst = seen.sortedByDescending { (_, first) -> first.second }
    val onePerReason = newFirst.groupBy { (file, _) -> file.reason }.entries
        .sortedWith(compareBy({ it.value.size }, { it.key }))
        .map { it.value.first() }
    return (onePerReason + newFirst).distinctBy { (file, _) -> file.assetId }
}

/**
 * One line for each file, at most [limit], so a file can be followed through the
 * log by the same short hash as in its `[DRIVE] job` lines. New ones are key
 * events as well.
 */
internal fun recordMismatches(
    store: DriveUploadStore,
    files: List<DriveMismatch>,
    clearedGroups: Collection<String>,
    now: Long = System.currentTimeMillis(),
    limit: Int = 20,
) {
    clearedGroups.forEach(store::forgetMismatches)
    val day = SimpleDateFormat("yyyy-MM-dd", Locale.US)
    val seen = mismatchOrder(files.map { it to store.mismatchSeen(it.assetId, it.driveFileId, now) })
    for ((file, first) in seen.take(limit)) {
        val line = "[FREE] blocked_file asset=${DriveLog.shortHash(file.assetId)} " +
            "post=${DriveLog.shortHash(file.postKey)} type=${file.type} reason=${file.reason} " +
            "first_seen=${day.format(Date(first.first))} time=${file.time} source=${file.source}"
        if (first.second) DriveLog.event(line) else DriveLog.d(line)
    }
    if (seen.size > limit) DriveLog.d("[FREE] blocked_file more=${seen.size - limit}")
}
