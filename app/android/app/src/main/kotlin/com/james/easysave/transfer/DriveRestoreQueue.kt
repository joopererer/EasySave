package com.james.easysave.transfer

import android.content.Context
import com.james.easysave.drive.DriveApiClient
import com.james.easysave.drive.DriveAuthManager
import com.james.easysave.drive.DriveJobState
import com.james.easysave.drive.DriveLog
import com.james.easysave.drive.DriveUploadStore
import com.james.easysave.drive.DriveViewCache
import java.io.File
import java.util.UUID
import org.json.JSONObject

internal class DriveRestoreQueue(
    private val context: Context,
    private val scheduler: TransferScheduler,
    private val availableSpace: () -> Long = { context.filesDir.usableSpace },
    private val viewCache: DriveViewCache = DriveViewCache(File(context.cacheDir, "drive_view")),
) {
    class Rejected(val code: String) : Exception(code)

    fun enqueue(requests: List<Map<*, *>>): List<String> {
        val auth = DriveAuthManager.getInstance(context)
        val account = auth.thumbnailAccountKey()
            ?.takeIf { auth.hasDriveScopeCached() && !auth.needsReauth() }
            ?: throw Rejected("needs_auth")
        val batchId = "drive-restore-${UUID.randomUUID()}"
        val planned = linkedMapOf<String, Pair<TransferJob, DriveRestoreSource>>()
        DriveUploadStore(context).use { store ->
            val catalog = store.getAllRemoteMediaCaches().associateBy { it.assetId }
            val posts = store.getAllPostCaches().associateBy { it.postKey }
            for (request in requests) {
                val platform = request["platform"] as? String ?: throw Rejected("invalid_asset")
                val postId = request["postId"] as? String ?: throw Rejected("invalid_asset")
                val itemIndex = (request["itemIndex"] as? Number)?.toInt() ?: throw Rejected("invalid_asset")
                val role = request["role"] as? String ?: throw Rejected("invalid_asset")
                val live = request["live"] == true
                val group = if (live) listOf("main", "live_video", "xmp") else listOf(role)
                val original = request["filename"] as? String ?: throw Rejected("missing_metadata")
                val savedAt = (request["savedAt"] as? Number)?.toLong() ?: throw Rejected("missing_metadata")
                val postFiles = posts["$platform:$postId"]
                    ?.let { runCatching { JSONObject(it.jsonContent).optJSONArray("files") }.getOrNull() }
                for (member in group) {
                    val assetId = DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, member)
                    if (assetId in planned) continue
                    val binding = store.getJob(assetId)
                    val remote = catalog[assetId]
                    val done = binding?.takeIf { it.state == DriveJobState.DONE }
                    val jsonFile = postFiles?.let { files ->
                        (0 until files.length()).asSequence().mapNotNull(files::optJSONObject)
                            .firstOrNull {
                                it.optInt("itemIndex") == itemIndex && it.optString("role", "main") == member
                            }
                    }
                    val jsonId = jsonFile?.optString("driveFileId")?.takeIf { it.isNotBlank() }
                    val fileId = remote?.driveFileId ?: done?.driveFileId ?: jsonId
                        ?: throw Rejected("cloud_missing")
                    if (binding?.state == DriveJobState.CLOUD_MISSING && binding.driveFileId == fileId) {
                        throw Rejected("cloud_missing")
                    }
                    val matching = done?.takeIf { it.driveFileId == fileId }
                    val matchingJson = jsonFile?.takeIf { jsonId == fileId }
                    val md5 = remote?.md5 ?: matching?.md5 ?:
                        matchingJson?.optString("md5")?.takeIf { it.isNotBlank() } ?: throw Rejected("missing_metadata")
                    val bytes = remote?.size ?: matching?.expectedSize ?:
                        matchingJson?.optLong("size", -1)?.takeIf { it >= 0 } ?: throw Rejected("missing_metadata")
                    val name = matching?.fileName ?: matchingJson?.optString("fileName")?.takeIf { it.isNotBlank() } ?: when (member) {
                        role -> original
                        else -> throw Rejected("missing_metadata")
                    }
                    val mime = matching?.mimeType ?: when (member) {
                        "xmp" -> "application/rdf+xml"
                        "live_video" -> "video/mp4"
                        else -> request["mime"] as? String
                    }
                    val source = DriveRestoreSource(fileId, assetId, account, md5, bytes, name, savedAt, group.size)
                    val job = TransferJob(
                        jobId = "$batchId-${planned.size}",
                        batchId = batchId,
                        pairId = if (live) "$batchId:$platform:$postId:$itemIndex" else null,
                        category = if (mime?.startsWith("image/") == true) JobCategory.IMAGE else JobCategory.LARGE_FILE,
                        platform = platform,
                        postId = postId,
                        itemIndex = itemIndex,
                        mime = mime,
                        totalBytes = bytes,
                    )
                    planned[assetId] = job to DriveRestoreSource.fromJson(source.toJson())
                }
            }
        }
        if (planned.isEmpty()) return emptyList()
        requireSpace(planned.values.map { it.second.size }, availableSpace())
        val dir = File(context.filesDir, "transfers")
        var viewReuseHit = 0
        for ((job, source) in planned.values) {
            val cached = viewCache.getVerifiedFileIfPresent(
                driveFileId = source.fileId,
                expectedSize = source.size,
                expectedMd5 = source.md5,
            )
            val localSourcePath = cached?.absolutePath
            if (localSourcePath != null) viewReuseHit++
            TransferMeta.write(
                File(dir, "${job.jobId}.meta"),
                TransferMeta(
                    url = source.url.toString(),
                    total = source.size,
                    mime = job.mime,
                    driveRestore = source.toJson(),
                    localSourcePath = localSourcePath,
                ),
            )
        }
        if (viewReuseHit > 0) {
            DriveLog.d("[FREE] view_reuse hit=$viewReuseHit")
        }
        TransferService.startService(context)
        val jobs = planned.values.map { it.first.copy(batchTotalCount = planned.size) }
        scheduler.send(SchedulerEvent.EnqueueRestore(jobs))
        return jobs.map { it.jobId }
    }

    companion object {
        fun requireSpace(sizes: List<Long>, available: Long) {
            if (minimumSpace(sizes) > available) throw Rejected("storage_full")
        }

        fun minimumSpace(sizes: List<Long>): Long {
            val sum = sizes.fold(0L) { total, size -> Math.addExact(total, size) }
            return Math.addExact(sum, sum / 10 + if (sum % 10 == 0L) 0 else 1)
        }
    }
}
