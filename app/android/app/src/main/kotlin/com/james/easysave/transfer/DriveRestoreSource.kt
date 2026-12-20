package com.james.easysave.transfer

import com.james.easysave.drive.DriveApiClient
import com.james.easysave.drive.DriveTokenProvider
import androidx.exifinterface.media.ExifInterface
import android.media.MediaMetadataRetriever
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject
import java.io.File

/** Drive file identity and verification data. Credentials stay in the token provider. */
internal data class DriveRestoreSource(
    val fileId: String,
    val assetId: String,
    val accountKey: String,
    val md5: String,
    val size: Long,
    val originalName: String,
    val savedAt: Long,
    val groupSize: Int = 1,
    val restoreStartedAtMicros: Long? = null,
) {
    val role: String get() = assetId.substringAfterLast(':')
    val url: HttpUrl get() = "https://www.googleapis.com/drive/v3/files".toHttpUrl()
        .newBuilder().addPathSegment(fileId).addQueryParameter("alt", "media").build()

    val metadataUrl: HttpUrl get() = url.newBuilder()
        .removeAllQueryParameters("alt")
        .addQueryParameter("fields", "id,trashed,md5Checksum,size").build()

    fun toJson(): JSONObject = JSONObject()
        .put("fileId", fileId)
        .put("assetId", assetId)
        .put("accountKey", accountKey)
        .put("md5", md5)
        .put("size", size)
        .put("originalName", originalName)
        .put("savedAt", savedAt)
        .put("groupSize", groupSize)
        .put("restoreStartedAtMicros", restoreStartedAtMicros)

    fun matches(file: File): Boolean =
        file.isFile && file.length() == size &&
            DriveApiClient.computeFileMd5(file).equals(md5, ignoreCase = true)

    fun originalTime(file: File, mime: String): Long {
        val embedded = runCatching {
            if (mime.startsWith("image/")) {
                ExifInterface(file).dateTimeOriginal
            } else if (mime.startsWith("video/")) {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(file.path)
                    val raw = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DATE)
                    java.text.SimpleDateFormat("yyyyMMdd'T'HHmmss.SSS'Z'", java.util.Locale.ROOT).apply {
                        timeZone = java.util.TimeZone.getTimeZone("UTC")
                        isLenient = false
                    }.parse(raw.orEmpty())?.time ?: -1L
                } finally {
                    retriever.release()
                }
            } else -1L
        }.getOrNull()
        return embedded?.takeIf { it > 0 } ?: savedAt
    }

    companion object {
        fun fromJson(json: JSONObject): DriveRestoreSource = DriveRestoreSource(
            fileId = json.getString("fileId"),
            assetId = json.getString("assetId"),
            accountKey = json.getString("accountKey"),
            md5 = json.getString("md5"),
            size = json.getLong("size"),
            originalName = json.getString("originalName"),
            savedAt = json.getLong("savedAt"),
            groupSize = json.optInt("groupSize", 1),
            restoreStartedAtMicros = json.optLong("restoreStartedAtMicros").takeIf { it > 0 },
        ).also {
            require(it.fileId.isNotBlank() && it.assetId.isNotBlank() && it.accountKey.isNotBlank())
            require(it.size >= 0 && it.md5.matches(Regex("[0-9a-fA-F]{32}")))
            require(isSafeRestoreName(it.originalName))
            require(it.groupSize in 1..3)
        }

        fun isSafeRestoreName(name: String): Boolean =
            name.isNotBlank() && name.length <= 240 && name !in setOf(".", "..") &&
                name.none { it == '/' || it == '\\' || it.isISOControl() }
    }
}

/** One refresh per worker attempt. This object never attaches credentials to a CDN request. */
internal class DriveRestoreAuthorization(private val provider: DriveTokenProvider) {
    private var token: String? = null
    private var refreshed = false

    suspend fun authorize(builder: Request.Builder, target: HttpUrl) {
        builder.removeHeader("Authorization")
        if (!isDriveApi(target)) return
        val accessToken = token ?: provider.getAccessToken().also { token = it }
        builder.header("Authorization", "Bearer $accessToken")
    }

    suspend fun refreshAfterUnauthorized(response: Response): Boolean {
        if (response.code != 401 || refreshed || !isDriveApi(response.request.url)) return false
        val failed = token ?: return false
        response.close()
        refreshed = true
        token = provider.refreshAccessToken(failed)
        return true
    }

    companion object {
        fun allows(url: HttpUrl): Boolean =
            url.isHttps && url.username.isEmpty() && url.password.isEmpty() && url.port == 443 &&
                (isDriveApi(url) || url.host.endsWith(".googleusercontent.com"))

        private fun isDriveApi(url: HttpUrl): Boolean =
            url.isHttps && url.username.isEmpty() && url.password.isEmpty() && url.port == 443 &&
                (url.host == "googleapis.com" || url.host.endsWith(".googleapis.com"))
    }
}
