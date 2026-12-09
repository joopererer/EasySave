package com.james.easysave.drive

import com.james.easysave.transfer.DriveRestoreSource
import com.james.easysave.transfer.TransferChannels

internal class DriveRestoreLedger(private val store: DriveUploadStore) {
    companion object {
        const val MISSING_REASON = "restore_cloud_missing"
    }

    fun recordRestored(
        source: DriveRestoreSource,
        file: TransferChannels.AckHistoryFile,
    ): DriveUploadJob? {
        val assetId = DriveApiClient.buildMediaAssetId(file.platform, file.postId, file.itemIndex, file.role)
        if (file.assetId != source.assetId || file.driveFileId != source.fileId ||
            assetId != source.assetId || file.mediaId.isBlank()) return null
        val existing = store.getJob(source.assetId)
        if (existing != null && (existing.kind != DriveUploadJob.KIND_MEDIA ||
                existing.driveFileId != source.fileId || existing.state != DriveJobState.DONE)) return null

        val updated = (existing ?: DriveUploadJob(
            assetId = assetId,
            mediaId = file.mediaId,
            platform = file.platform,
            postId = file.postId,
            itemIndex = file.itemIndex,
            role = file.role,
            fileName = source.originalName,
            mimeType = file.mimeType ?: "application/octet-stream",
            downloadedAt = source.savedAt,
            expectedSize = source.size,
            uploadedBytes = source.size,
            state = DriveJobState.DONE,
            driveFileId = source.fileId,
            queueHidden = true,
            md5 = source.md5,
        )).copy(mediaId = file.mediaId, updatedAt = System.currentTimeMillis())
        store.upsertJob(updated)
        return updated
    }

    fun recordMissing(source: DriveRestoreSource): DriveUploadJob? {
        val remote = store.getRemoteMediaCache(source.fileId)
        if (remote?.assetId == source.assetId) store.markRemoteMediaTrashed(source.fileId)
        val existing = store.getJob(source.assetId) ?: missingBinding(source) ?: return null
        if (existing.kind != DriveUploadJob.KIND_MEDIA ||
            existing.driveFileId != source.fileId || existing.state != DriveJobState.DONE) return null
        return existing.copy(
            state = DriveJobState.CLOUD_MISSING,
            reason = MISSING_REASON,
            sessionUri = null,
            updatedAt = System.currentTimeMillis(),
        ).also(store::upsertJob)
    }

    private fun missingBinding(source: DriveRestoreSource): DriveUploadJob? {
        val mediaKey = source.assetId.substringBeforeLast(':')
        val postKey = mediaKey.substringBeforeLast('#')
        val platform = postKey.substringBefore(':')
        val postId = postKey.substringAfter(':', "")
        val itemIndex = mediaKey.substringAfterLast('#').toIntOrNull() ?: return null
        if (postId.isBlank() || itemIndex < 1 ||
            DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, source.role) != source.assetId) return null
        return DriveUploadJob(
            assetId = source.assetId,
            mediaId = "",
            platform = platform,
            postId = postId,
            itemIndex = itemIndex,
            role = source.role,
            fileName = source.originalName,
            mimeType = "application/octet-stream",
            downloadedAt = source.savedAt,
            expectedSize = source.size,
            state = DriveJobState.DONE,
            driveFileId = source.fileId,
            queueHidden = true,
            md5 = source.md5,
        )
    }
}
