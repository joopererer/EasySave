package com.james.easysave.transfer

import android.content.Context
import com.james.easysave.drive.DriveApiClient
import com.james.easysave.drive.DriveExistingFile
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
    class Rejected(val code: String, val item: String? = null) : Exception(code)

    // Local planning entry for JVM tests. Production checks live groups before dispatch.
    fun enqueue(requests: List<Map<*, *>>): List<String> =
        kotlinx.coroutines.runBlocking { enqueueVerified(requests) { true } }

    suspend fun enqueueVerified(
        requests: List<Map<*, *>>,
        refresh: (suspend (String, String) -> DriveExistingFile?)? = null,
        verifyMember: suspend (DriveRestoreSource) -> Boolean,
    ): List<String> {
        val batchId = "drive-restore-${UUID.randomUUID()}"
        val req = DriveLog.shortHash(batchId)
        val auth = DriveAuthManager.getInstance(context)
        val account = auth.thumbnailAccountKey()
            ?.takeIf { auth.hasDriveScopeCached() && !auth.needsReauth() }
            ?: throw Rejected("needs_auth")
        val planned = linkedMapOf<String, Pair<TransferJob, DriveRestoreSource>>()
        val groups = requests.groupBy {
            Triple(it["platform"] as? String ?: throw Rejected("invalid_asset"),
                it["postId"] as? String ?: throw Rejected("invalid_asset"),
                (it["itemIndex"] as? Number)?.toInt() ?: throw Rejected("invalid_asset"))
        }
        DriveUploadStore(context).use { store ->
            val cached = store.getAllRemoteMediaCaches(includeTrashed = true)
            val catalog = cached.filterNot { it.trashed }.associateBy { it.assetId }
            val trashed = cached.filter { it.trashed }.associateBy { it.assetId }
            val posts = store.getAllPostCaches().associateBy { it.postKey }
            for ((key, rows) in groups) {
                val (platform, postId, itemIndex) = key
                val prefix = "$platform:$postId#$itemIndex"
                val item = DriveLog.shortHash(prefix)
                val request = rows.first()
                DriveLog.d("[RESTORE] restore_request req=$req post=${DriveLog.shortHash(postId)} item=$item count=${rows.size}")
                val postFiles = posts["$platform:$postId"]
                    ?.let { runCatching { JSONObject(it.jsonContent).optJSONArray("files") }.getOrNull() }
                val json = postFiles?.let { files ->
                    (0 until files.length()).mapNotNull(files::optJSONObject)
                        .filter { it.optInt("itemIndex") == itemIndex }
                        .associateBy { it.optString("role", "main") }
                }.orEmpty()
                fun known(role: String): Boolean {
                    val id = "$prefix:$role"
                    return id in catalog || id in trashed || role in json || store.getJob(id) != null
                }
                val inputs = rows.associateBy { it["role"] }
                val live = rows.any { it["live"] == true } || "live_video" in inputs
                if (inputs.size != rows.size ||
                    rows.any { it["role"] != "main" && it["role"] != "live_video" } ||
                    (!live && (rows.size > 1 || known("live_video")))) {
                    DriveLog.d("[RESTORE] restore_reject req=$req item=$item reason=pair_ambiguous")
                    throw Rejected("pair_ambiguous")
                }
                val includeXmp = live && (known("xmp") || request["expectXmp"] == true)
                val roles = if (!live) listOf("main") else if (includeXmp)
                    listOf("main", "live_video", "xmp") else listOf("main", "live_video")
                // The other half of a pair that never left the phone is checked, not fetched.
                val kept = rows.filter { it["present"] == true }.mapNotNull { it["role"] as? String }.toSet()
                val sources = mutableListOf<Pair<DriveRestoreSource, String?>>()
                for (member in roles) {
                    val assetId = DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, member)
                    val asset = DriveLog.shortHash(assetId)
                    val fields = "req=$req item=$item asset=$asset role=$member"
                    DriveLog.d("[RESTORE] restore_expand $fields count=${roles.size}")
                    val binding = store.getJob(assetId)
                    val done = binding?.takeIf { it.state == DriveJobState.DONE }
                    val remote = catalog[assetId]
                    val jsonFile = json[member]
                    val jsonId = jsonFile?.optString("driveFileId")?.takeIf { it.isNotBlank() }
                    suspend fun resolve(fresh: DriveExistingFile?): Pair<DriveRestoreSource, String?> {
                        val fileId = fresh?.id ?: remote?.driveFileId?.takeIf { it.isNotBlank() }
                            ?: done?.driveFileId?.takeIf { it.isNotBlank() } ?: jsonId
                        val origin = when {
                            fresh != null -> "refresh_hit"
                            fileId == null -> "binding_missing"
                            remote?.driveFileId == fileId -> "catalog_hit"
                            done?.driveFileId == fileId -> "done_hit"
                            else -> "post_json_hit"
                        }
                        DriveLog.d("[RESTORE] restore_resolve $fields reason=$origin count=${if (fileId == null) 0 else 1}")
                        if (fileId == null) throw Rejected(when {
                            binding?.state == DriveJobState.CLOUD_MISSING -> "cloud_missing_state"
                            member == "live_video" -> "live_video_missing"
                            else -> "binding_missing"
                        })
                        if (fresh == null && (trashed[assetId]?.driveFileId == fileId ||
                            binding?.state == DriveJobState.CLOUD_MISSING)) {
                            throw Rejected("cloud_missing_state")
                        }
                        val matching = done?.takeIf { it.driveFileId == fileId }
                        val matchingJson = jsonFile?.takeIf { jsonId == fileId }
                        val md5 = listOf(fresh?.md5Checksum, remote?.takeIf { it.driveFileId == fileId }?.md5, matching?.md5, matchingJson?.optString("md5"))
                            .filterNotNull().firstOrNull { it.matches(Regex("[0-9a-fA-F]{32}")) }
                            ?: throw Rejected("missing_md5")
                        val bytes = listOfNotNull(fresh?.size, remote?.takeIf { it.driveFileId == fileId }?.size, matching?.expectedSize, matchingJson?.optLong("size"))
                            .firstOrNull { it > 0 } ?: throw Rejected("missing_size")
                        val input = inputs[member]
                        val name = listOfNotNull(matching?.fileName, matchingJson?.optString("fileName"),
                            input?.get("filename") as? String, fresh?.name,
                            if (member == "xmp") sources.first().first.originalName + ".xmp" else null)
                            .firstOrNull { it.isNotBlank() && DriveRestoreSource.isSafeRestoreName(it) }
                            ?: throw Rejected("missing_filename")
                        val savedAt = (request["savedAt"] as? Number)?.toLong() ?: throw Rejected("missing_metadata")
                        val mime = matching?.mimeType ?: when (member) {
                            "xmp" -> "application/rdf+xml"
                            "live_video" -> "video/mp4"
                            else -> input?.get("mime") as? String ?: matchingJson?.optString("mime")
                        }
                        if (sources.any { it.first.fileId == fileId } ||
                            live && member == "main" && mime?.startsWith("video/") == true ||
                            member == "live_video" && mime?.startsWith("image/") == true) {
                            throw Rejected("pair_ambiguous")
                        }
                        val source = DriveRestoreSource(fileId, assetId, account, md5, bytes, name, savedAt, roles.size,
                            restoreStartedAtMicros = (request["restoreStartedAtMicros"] as? Number)?.toLong())
                        if (live && fresh == null && !verifyMember(source)) throw Rejected("remote_unavailable")
                        return source to mime
                    }
                    try {
                        val resolved = try {
                            resolve(null)
                        } catch (miss: Rejected) {
                            if (refresh == null || miss.code in setOf("needs_auth", "pair_ambiguous", "remote_trashed") ||
                                member == "xmp" && request["allowMissingXmp"] == true) throw miss
                            // One exact asset lookup per unresolved role, never a full account scan.
                            DriveLog.d("[RESTORE] restore_resolve $fields reason=${miss.code} count=0")
                            val fresh = refresh(assetId, account) ?: throw miss
                            if (auth.thumbnailAccountKey() != account) throw Rejected("needs_auth")
                            val result = resolve(fresh)
                            store.upsertRemoteMediaCache(com.james.easysave.drive.DriveCachedRemoteMedia(
                                fresh.id, assetId, result.first.size, result.first.md5,
                                platform = platform, postId = postId, itemIndex = itemIndex, role = member,
                            ))
                            result
                        }
                        sources.add(resolved)
                    } catch (e: Rejected) {
                        if (e.code == "needs_auth") throw e
                        if (member == "xmp" && request["allowMissingXmp"] == true) {
                            DriveLog.d("[RESTORE] restore_resolve $fields reason=optional_xmp_skipped count=0")
                            continue
                        }
                        DriveLog.d("[RESTORE] restore_reject $fields reason=${e.code}")
                        if (member == "xmp") throw Rejected("xmp_unavailable", item)
                        throw e
                    }
                }
                if (live && !includeXmp) {
                    DriveLog.d("[RESTORE] restore_resolve req=$req item=$item role=xmp reason=optional_xmp_skipped count=0")
                }
                // Its sidecar was never released either.
                val wanted = if (kept.isEmpty()) sources else
                    sources.filter { it.first.role !in kept && it.first.role != "xmp" }
                for ((raw, mime) in wanted) {
                    val source = raw.copy(groupSize = wanted.size)
                    val job = TransferJob(
                        jobId = "$batchId-${planned.size}", batchId = batchId,
                        pairId = if (live && wanted.size > 1) "$batchId:$platform:$postId:$itemIndex" else null,
                        category = if (mime?.startsWith("image/") == true) JobCategory.IMAGE else JobCategory.LARGE_FILE,
                        platform = platform, postId = postId, itemIndex = itemIndex, mime = mime, totalBytes = source.size,
                    )
                    planned[source.assetId] = job to DriveRestoreSource.fromJson(source.toJson())
                }
            }
        }
        // Written into files that were backed up without it, as for downloads.
        val addSource = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getBoolean("flutter.saveProvenanceInImages", true)
        val provenance = requests.mapNotNull { row ->
            if (!addSource) return@mapNotNull null
            val map = (row["provenance"] as? Map<*, *>)?.entries
                ?.mapNotNull { (key, value) -> (key as? String)?.let { it to value } }?.toMap() ?: return@mapNotNull null
            val item = (row["itemIndex"] as? Number)?.toInt() ?: return@mapNotNull null
            DriveApiClient.buildMediaAssetId("${row["platform"]}", "${row["postId"]}", item, "${row["role"]}") to map
        }.toMap()
        if (auth.thumbnailAccountKey() != account || auth.needsReauth()) throw Rejected("needs_auth")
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
                    provenance = provenance[source.assetId],
                ),
            )
        }
        if (viewReuseHit > 0) {
            DriveLog.d("[FREE] view_reuse hit=$viewReuseHit")
        }
        TransferService.startService(context)
        val jobs = planned.values.map { it.first.copy(batchTotalCount = planned.size) }
        scheduler.send(SchedulerEvent.EnqueueRestore(jobs))
        DriveLog.d("[RESTORE] restore_enqueue req=$req count=${jobs.size} reuse_count=$viewReuseHit")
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
