package com.james.easysave

import android.content.Context
import android.os.Build
import android.provider.MediaStore

/** Which media files the app may only change after the user agreed. */
internal object WriteAccess {
    private const val CHUNK = 400

    /**
     * The [ids] this app did not create. Without an answer for a file it counts
     * as foreign: the request then covers it. Queries the media index, so call
     * it off the main thread.
     */
    fun foreign(context: Context, ids: List<String>): List<String> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        val own = HashSet<String>()
        for (chunk in ids.filter { it.toLongOrNull() != null }.chunked(CHUNK)) {
            try {
                context.contentResolver.query(
                    MediaStore.Files.getContentUri("external"),
                    arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.OWNER_PACKAGE_NAME),
                    "${MediaStore.MediaColumns._ID} IN (${chunk.joinToString(",") { "?" }})",
                    chunk.toTypedArray(), null,
                )?.use {
                    while (it.moveToNext()) if (it.getString(1) == context.packageName) own.add(it.getLong(0).toString())
                }
            } catch (_: Exception) {
                // Asked for together with the others.
            }
        }
        return ids.filterNot(own::contains)
    }
}
