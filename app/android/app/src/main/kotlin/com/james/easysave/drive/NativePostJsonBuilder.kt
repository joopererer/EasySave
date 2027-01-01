package com.james.easysave.drive

import com.james.easysave.transfer.TransferJob
import org.json.JSONArray
import org.json.JSONObject

/**
 * Builds `posts/<platform>_<postId>.json` on the native side (build 110).
 *
 * The post JSON must not depend on a live Flutter engine: the background
 * bubble engine may be the only one alive when the last file of a post
 * finishes uploading. Everything needed is already on this side —
 * drive_upload.db holds one `done` row per backed-up file (with its Drive file
 * id and MD5), transfer.db holds the download facts, and the post metadata
 * (source URL / title / author / AI label) arrives with `ackHistoryWritten`.
 *
 * Only user-visible metadata is emitted; cookies, tokens and URL queries never
 * reach this file.
 */
class NativePostJsonBuilder(
    private val jobStore: DriveJobStore,
    private val postMetaStore: DrivePostMetaStore,
    private val transferJobsProvider: () -> List<TransferJob> = { emptyList() },
    private val thumbIdFor: (DriveUploadJob) -> String? = { null },
) {
    companion object {
        const val SCHEMA = 2

        /** Present when the file on the phone got source information after its backup. */
        const val CONTENT_LINK = "contentLink"

        fun postKey(platform: String, postId: String) = "$platform:$postId"

        fun postAssetId(platform: String, postId: String) = "post:${postKey(platform, postId)}"

        fun roleOrder(role: String): Int = when (role) {
            "main" -> 0
            "live_video" -> 1
            "xmp" -> 2
            else -> 3
        }

        /** File name used on Drive for this post JSON. */
        fun postMetaFileName(platform: String, postId: String): String =
            "${platform.trim().lowercase()}_${postId.trim()}.json"
    }

    /**
     * Returns the JSON body for this post, or null when nothing of it is backed
     * up (a post JSON describing zero files would be a lie).
     */
    fun build(platform: String, postId: String, tags: PostTags = PostTags()): String? {
        val canonicalPlatform = platform.trim().lowercase()
        val canonicalPost = postId.trim()
        if (canonicalPlatform.isBlank() || canonicalPost.isBlank()) return null

        val media = jobStore.getAllJobs()
            .filter {
                it.kind == DriveUploadJob.KIND_MEDIA &&
                    it.platform == canonicalPlatform &&
                    it.postId == canonicalPost &&
                    it.inCloud
            }
            .sortedWith(compareBy({ it.itemIndex }, { roleOrder(it.role) }, { it.assetId }))
        if (media.isEmpty()) return null

        val meta = postMetaStore.getPostMeta(postKey(canonicalPlatform, canonicalPost))
        val transferJobs = try {
            transferJobsProvider().filter {
                it.platform?.trim()?.lowercase() == canonicalPlatform && it.postId?.trim() == canonicalPost
            }
        } catch (_: Throwable) {
            emptyList()
        }

        val downloadedAt = when {
            (meta?.downloadedAt ?: 0L) > 0L -> meta!!.downloadedAt
            transferJobs.isNotEmpty() -> transferJobs.minOf { it.createdAt }
            else -> media.minOf { it.downloadedAt }
        }
        val title = meta?.title?.takeIf { it.isNotBlank() }
            ?: transferJobs.firstNotNullOfOrNull { it.title?.takeIf { t -> t.isNotBlank() } }

        val root = JSONObject()
        root.put("schema", SCHEMA)
        root.put("tags", JSONArray(tags.names))
        root.put("tagsUpdatedAt", tags.version)
        root.put("platform", canonicalPlatform)
        root.put("postId", canonicalPost)
        meta?.sourceUrl?.takeIf { it.isNotBlank() }?.let { root.put("sourceUrl", it) }
        title?.let { root.put("title", it) }
        meta?.author?.takeIf { it.isNotBlank() }?.let {
            root.put("author", JSONObject().put("name", it))
        }
        root.put("downloadedAt", downloadedAt)
        meta?.aiLabel?.takeIf { it.isNotBlank() }?.let { root.put("aiLabel", it) }
        meta?.aiLabelSource?.takeIf { it.isNotBlank() }?.let { root.put("aiLabelSource", it) }
        meta?.localDeletedAt?.let { deletedAt ->
            root.put("localDeleted", true)
            root.put("localDeletedAt", deletedAt)
        }

        val files = JSONArray()
        for (job in media) {
            val file = JSONObject()
            file.put("itemIndex", job.itemIndex)
            file.put("role", job.role)
            file.put("assetId", job.assetId)
            file.put("driveFileId", job.driveFileId)
            thumbIdFor(job)?.takeIf { it.isNotBlank() }?.let { file.put("thumbDriveFileId", it) }
            file.put("fileName", job.fileName)
            file.put("mime", job.mimeType)
            file.put("size", job.expectedSize)
            job.md5?.takeIf { it.isNotBlank() }?.let { file.put("md5", it) }
            jobStore.contentLink(job.assetId)?.takeIf { it.originalMd5.equals(job.md5, ignoreCase = true) }?.let {
                file.put(
                    CONTENT_LINK,
                    JSONObject().put("originalMd5", it.originalMd5).put("originalSize", it.originalSize)
                        .put("writtenMd5", it.writtenMd5).put("writtenSize", it.writtenSize),
                )
            }
            // build 111 fix 4: the local record was deleted but the Drive copy
            // kept — the JSON must still list the file (every Drive file is
            // findable here) and flag it so a future restore is the user's call.
            job.localDeletedAt?.let { deletedAt ->
                file.put("localDeleted", true)
                file.put("localDeletedAt", deletedAt)
            }
            files.put(file)
        }
        root.put("files", files)
        return root.toString()
    }
}
