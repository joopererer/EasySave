package com.james.easysave.drive

import android.content.Context
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import com.james.easysave.MediaStoreBridge

/** Pixel size from the file itself; MediaStore may still describe a replaced one. */
internal object MediaFrame {
    fun read(context: Context, mediaId: String): Pair<Int, Int>? = try {
        val info = MediaStoreBridge.resolvePresentMedia(context, mediaId)
        when {
            info == null -> null
            info.mimeType.startsWith("video/") -> {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(context, info.uri)
                    val width = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                    val height = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                    size(width?.toIntOrNull(), height?.toIntOrNull())
                } finally {
                    retriever.release()
                }
            }
            else -> {
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                context.contentResolver.openInputStream(info.uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
                size(bounds.outWidth, bounds.outHeight)
            }
        }
    } catch (_: Exception) {
        null
    }

    private fun size(width: Int?, height: Int?): Pair<Int, Int>? =
        if (width != null && height != null && width > 0 && height > 0) width to height else null
}
