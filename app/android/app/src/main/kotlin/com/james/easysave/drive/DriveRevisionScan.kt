package com.james.easysave.drive

import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.time.Instant

/**
 * Developer diagnostic: how many media files on Drive have more than one
 * version, so an original replaced by an earlier build may still be there.
 * Reads lists only. The log has counts and days, no names or ids.
 */
class DriveRevisionScan(
    private val api: DriveApiClient,
    private val tokens: DriveTokenProvider,
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    data class Result(val files: Int, val multiple: Int, val oldestDays: Long?, val failed: Int) {
        fun toMap() = mapOf(
            "files" to files, "multiple" to multiple, "oldestDays" to oldestDays, "failed" to failed,
        )
    }

    suspend fun run(): Result = coroutineScope {
        val start = nowMs()
        val media = api.listMediaFilesBaseline(tokens).filter { it.kind == DriveUploadJob.KIND_MEDIA && !it.trashed }
        val slots = Semaphore(4)
        val lists = media.map { file ->
            async {
                slots.withPermit {
                    try {
                        api.listRevisionTimes(file.fileId, tokens)
                    } catch (e: DriveApiException) {
                        // One file may refuse; without a sign-in all of them do.
                        if (e.code == "needs_auth") throw e
                        null
                    }
                }
            }
        }.awaitAll()
        val multiple = lists.filterNotNull().filter { it.size > 1 }
        val oldest = multiple.flatten().mapNotNull { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() }.minOrNull()
        Result(
            files = media.size,
            multiple = multiple.size,
            oldestDays = oldest?.let { ((start - it) / 86_400_000L).coerceAtLeast(0L) },
            failed = lists.count { it == null },
        ).also {
            DriveLog.d(
                "[DRIVE] revision_scan files=${it.files} multiple=${it.multiple} " +
                    "oldest_days=${it.oldestDays ?: "none"} failed=${it.failed} ms=${nowMs() - start}",
            )
        }
    }
}
