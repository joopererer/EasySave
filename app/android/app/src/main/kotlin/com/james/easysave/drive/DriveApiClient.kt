package com.james.easysave.drive

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.BufferedSink
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

interface DriveTokenProvider {
    suspend fun getAccessToken(): String
    suspend fun refreshAccessToken(): String
}

class DriveApiException(
    val code: String,
    override val message: String,
    val statusCode: Int? = null,
) : Exception(message)

data class DriveUploadResult(
    val driveFileId: String,
    val md5Checksum: String,
    val uploadedBytes: Long,
)

/**
 * OkHttp 5.5.1 based Google Drive REST v3 client implementing:
 * - Folder lookup & creation ("EasySave")
 * - Resumable upload with configurable chunk size (default 8 MiB)
 * - Resume offset query via "Content-Range: bytes * /<total>"
 * - 308 Resume Incomplete + Range header parsing
 * - 404/410 expired session recreation
 * - 401 single token refresh & retry
 * - md5Checksum verification against local MD5
 */
class DriveApiClient(
    private val client: OkHttpClient = defaultClient(),
    private val apiBaseUrl: HttpUrl = "https://www.googleapis.com".toHttpUrl(),
    private val uploadBaseUrl: HttpUrl = "https://www.googleapis.com/upload".toHttpUrl(),
    private val chunkSizeBytes: Long = DEFAULT_CHUNK_SIZE_BYTES,
) {
    companion object {
        const val DEFAULT_CHUNK_SIZE_BYTES = 8L * 1024L * 1024L // 8 MiB (multiple of 256 KiB)
        const val FOLDER_MIME = "application/vnd.google-apps.folder"
        private val JSON_MEDIA_TYPE = "application/json; charset=UTF-8".toMediaType()
        private val EMPTY_BODY = ByteArray(0).toRequestBody(null, 0, 0)

        fun defaultClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .writeTimeout(60, TimeUnit.SECONDS)
            .build()

        fun computeFileMd5(file: File): String {
            val md = MessageDigest.getInstance("MD5")
            val buf = ByteArray(64 * 1024)
            file.inputStream().use { input ->
                while (true) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    md.update(buf, 0, n)
                }
            }
            return md.digest().joinToString("") { "%02x".format(it) }
        }

        /**
         * Parses Google Drive 308 `Range: bytes=0-<end>` header and returns the next byte offset (`end + 1`).
         * Returns 0 if the header is missing or malformed.
         */
        fun parseRangeNextOffset(rangeHeader: String?): Long {
            if (rangeHeader.isNullOrBlank()) return 0L
            val match = Regex("""bytes=0-(\d+)""").find(rangeHeader.trim()) ?: return 0L
            val end = match.groupValues[1].toLongOrNull() ?: return 0L
            return (end + 1L).coerceAtLeast(0L)
        }
    }

    suspend fun ensureFolder(
        folderName: String,
        tokenProvider: DriveTokenProvider,
    ): String {
        val searchUrl = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter(
                "q",
                "name='${folderName.replace("'", "\\'")}' and mimeType='$FOLDER_MIME' and trashed=false",
            )
            .addQueryParameter("fields", "files(id,name)")
            .addQueryParameter("spaces", "drive")
            .build()

        executeWithAuthRetry("folder_search", tokenProvider) { token ->
            Request.Builder()
                .url(searchUrl)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("folder_search_failed", "HTTP ${resp.code}", resp.code)
            }
            val body = resp.body.string()
            val files = JSONObject(body).optJSONArray("files") ?: JSONArray()
            if (files.length() > 0) {
                val id = files.getJSONObject(0).optString("id")
                if (id.isNotBlank()) return id
            }
        }

        val createUrl = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter("fields", "id")
            .build()
        val payload = JSONObject().apply {
            put("name", folderName)
            put("mimeType", FOLDER_MIME)
        }.toString()

        executeWithAuthRetry("folder_create", tokenProvider) { token ->
            Request.Builder()
                .url(createUrl)
                .header("Authorization", "Bearer $token")
                .post(payload.toRequestBody(JSON_MEDIA_TYPE))
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("folder_create_failed", "HTTP ${resp.code}", resp.code)
            }
            val id = JSONObject(resp.body.string()).optString("id")
            if (id.isBlank()) {
                throw DriveApiException("folder_create_failed", "Missing folder id in response", resp.code)
            }
            return id
        }
    }

    suspend fun uploadFileResumable(
        uploadId: String,
        file: File,
        fileName: String,
        mimeType: String,
        folderId: String,
        assetId: String?,
        tokenProvider: DriveTokenProvider,
        store: DriveSessionStore? = null,
        onProgress: ((uploadedBytes: Long, totalBytes: Long) -> Unit)? = null,
    ): DriveUploadResult {
        if (!file.isFile) {
            throw DriveApiException("file_not_found", "Local file does not exist")
        }
        val totalSize = file.length()
        val localMd5 = computeFileMd5(file)
        val existing = store?.get(uploadId)

        var sessionUri = existing?.sessionUri?.takeIf { it.isNotBlank() }
        var offset = 0L

        fun persist(
            state: DriveUploadState,
            currentUri: String? = sessionUri,
            uploaded: Long = offset,
            driveFileId: String? = null,
            error: String? = null,
        ) {
            store?.upsert(
                DriveUploadSession(
                    uploadId = uploadId,
                    localPath = file.absolutePath,
                    fileName = fileName,
                    mimeType = mimeType,
                    folderId = folderId,
                    assetId = assetId,
                    fileSize = totalSize,
                    localMd5 = localMd5,
                    sessionUri = currentUri,
                    uploadedBytes = uploaded,
                    state = state,
                    driveFileId = driveFileId,
                    errorMessage = error,
                    updatedAt = System.currentTimeMillis(),
                ),
            )
        }

        persist(DriveUploadState.RUNNING)

        try {
            if (sessionUri != null) {
                val probe = queryUploadOffset(sessionUri, totalSize, tokenProvider)
                when (probe) {
                    is OffsetProbeResult.Completed -> {
                        val result = verifyAndBuildResult(probe.json, localMd5, totalSize)
                        persist(DriveUploadState.COMPLETED, sessionUri, totalSize, result.driveFileId, null)
                        onProgress?.invoke(totalSize, totalSize)
                        return result
                    }
                    is OffsetProbeResult.ResumeAt -> {
                        offset = probe.offset.coerceIn(0L, totalSize)
                        onProgress?.invoke(offset, totalSize)
                    }
                    OffsetProbeResult.SessionExpired -> {
                        sessionUri = null
                        offset = 0L
                    }
                }
            }

            if (sessionUri == null) {
                sessionUri = createResumableSession(
                    fileName = fileName,
                    mimeType = mimeType,
                    folderId = folderId,
                    assetId = assetId,
                    totalSize = totalSize,
                    tokenProvider = tokenProvider,
                )
                offset = 0L
                persist(DriveUploadState.RUNNING, sessionUri, 0L)
            }

            if (totalSize == 0L) {
                val completedJson = uploadEmptyFile(sessionUri, tokenProvider)
                val result = verifyAndBuildResult(completedJson, localMd5, 0L)
                persist(DriveUploadState.COMPLETED, sessionUri, 0L, result.driveFileId, null)
                onProgress?.invoke(0L, 0L)
                return result
            }

            var recreatedOnExpiry = false
            while (offset < totalSize) {
                val remaining = totalSize - offset
                val chunkLen = minOf(chunkSizeBytes, remaining)
                val chunkEnd = offset + chunkLen - 1L
                val currentSessionUri = sessionUri!!

                val chunkResult = uploadChunk(
                    sessionUri = currentSessionUri,
                    file = file,
                    offset = offset,
                    chunkLen = chunkLen,
                    totalSize = totalSize,
                    mimeType = mimeType,
                    tokenProvider = tokenProvider,
                )

                when (chunkResult) {
                    is ChunkUploadResult.Incomplete -> {
                        offset = if (chunkResult.nextOffset > offset) {
                            chunkResult.nextOffset
                        } else {
                            chunkEnd + 1L
                        }
                        persist(DriveUploadState.RUNNING, currentSessionUri, offset)
                        onProgress?.invoke(offset, totalSize)
                    }
                    is ChunkUploadResult.Completed -> {
                        val result = verifyAndBuildResult(chunkResult.json, localMd5, totalSize)
                        persist(DriveUploadState.COMPLETED, currentSessionUri, totalSize, result.driveFileId, null)
                        onProgress?.invoke(totalSize, totalSize)
                        return result
                    }
                    ChunkUploadResult.SessionExpired -> {
                        if (recreatedOnExpiry) {
                            throw DriveApiException("session_expired", "Upload session expired repeatedly", 410)
                        }
                        recreatedOnExpiry = true
                        sessionUri = createResumableSession(
                            fileName = fileName,
                            mimeType = mimeType,
                            folderId = folderId,
                            assetId = assetId,
                            totalSize = totalSize,
                            tokenProvider = tokenProvider,
                        )
                        offset = 0L
                        persist(DriveUploadState.RUNNING, sessionUri, 0L)
                    }
                }
            }

            throw DriveApiException("unexpected_eof", "Reached end of file without completion response")
        } catch (e: DriveApiException) {
            val state = if (e.code == "needs_auth") DriveUploadState.NEEDS_AUTH else DriveUploadState.FAILED
            persist(state, sessionUri, offset, null, e.message)
            throw e
        } catch (t: Throwable) {
            persist(DriveUploadState.FAILED, sessionUri, offset, null, t.message ?: "upload_error")
            throw t
        }
    }

    private sealed interface OffsetProbeResult {
        data class ResumeAt(val offset: Long) : OffsetProbeResult
        data class Completed(val json: JSONObject) : OffsetProbeResult
        data object SessionExpired : OffsetProbeResult
    }

    private sealed interface ChunkUploadResult {
        data class Incomplete(val nextOffset: Long) : ChunkUploadResult
        data class Completed(val json: JSONObject) : ChunkUploadResult
        data object SessionExpired : ChunkUploadResult
    }

    private suspend fun createResumableSession(
        fileName: String,
        mimeType: String,
        folderId: String,
        assetId: String?,
        totalSize: Long,
        tokenProvider: DriveTokenProvider,
    ): String {
        val url = uploadBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter("uploadType", "resumable")
            .addQueryParameter("fields", "id,name,md5Checksum,size")
            .build()

        val metadata = JSONObject().apply {
            put("name", fileName)
            put("parents", JSONArray().put(folderId))
            if (!assetId.isNullOrBlank()) {
                put("appProperties", JSONObject().put("assetId", assetId))
            }
        }.toString()

        executeWithAuthRetry("session_init", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .header("X-Upload-Content-Type", mimeType)
                .header("X-Upload-Content-Length", totalSize.toString())
                .post(metadata.toRequestBody(JSON_MEDIA_TYPE))
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("session_init_failed", "HTTP ${resp.code}", resp.code)
            }
            val location = resp.header("Location")
            if (location.isNullOrBlank()) {
                throw DriveApiException("missing_location", "No Location header in resumable init", resp.code)
            }
            return location
        }
    }

    private suspend fun queryUploadOffset(
        sessionUri: String,
        totalSize: Long,
        tokenProvider: DriveTokenProvider,
    ): OffsetProbeResult {
        val url = sessionUri.toHttpUrl()
        executeWithAuthRetry("offset_probe", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .header("Content-Range", "bytes */$totalSize")
                .put(EMPTY_BODY)
                .build()
        }.use { resp ->
            return when (resp.code) {
                308 -> OffsetProbeResult.ResumeAt(parseRangeNextOffset(resp.header("Range")))
                200, 201 -> OffsetProbeResult.Completed(JSONObject(resp.body.string()))
                404, 410 -> OffsetProbeResult.SessionExpired
                else -> throw DriveApiException("offset_probe_failed", "HTTP ${resp.code}", resp.code)
            }
        }
    }

    private suspend fun uploadEmptyFile(
        sessionUri: String,
        tokenProvider: DriveTokenProvider,
    ): JSONObject {
        val url = sessionUri.toHttpUrl()
        executeWithAuthRetry("chunk_empty", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .put(EMPTY_BODY)
                .build()
        }.use { resp ->
            if (resp.code == 200 || resp.code == 201) {
                return JSONObject(resp.body.string())
            }
            throw DriveApiException("upload_failed", "HTTP ${resp.code}", resp.code)
        }
    }

    private suspend fun uploadChunk(
        sessionUri: String,
        file: File,
        offset: Long,
        chunkLen: Long,
        totalSize: Long,
        mimeType: String,
        tokenProvider: DriveTokenProvider,
    ): ChunkUploadResult {
        val url = sessionUri.toHttpUrl()
        val end = offset + chunkLen - 1L
        val mediaType = mimeType.toMediaType()

        executeWithAuthRetry("chunk_put", tokenProvider, bytes = chunkLen) { token ->
            val body = object : RequestBody() {
                override fun contentType() = mediaType
                override fun contentLength() = chunkLen
                override fun writeTo(sink: BufferedSink) {
                    val buf = ByteArray(64 * 1024)
                    RandomAccessFile(file, "r").use { raf ->
                        raf.seek(offset)
                        var left = chunkLen
                        while (left > 0) {
                            val toRead = minOf(buf.size.toLong(), left).toInt()
                            val n = raf.read(buf, 0, toRead)
                            if (n <= 0) break
                            sink.write(buf, 0, n)
                            left -= n
                        }
                    }
                }
            }
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .header("Content-Range", "bytes $offset-$end/$totalSize")
                .put(body)
                .build()
        }.use { resp ->
            return when (resp.code) {
                308 -> ChunkUploadResult.Incomplete(parseRangeNextOffset(resp.header("Range")))
                200, 201 -> ChunkUploadResult.Completed(JSONObject(resp.body.string()))
                404, 410 -> ChunkUploadResult.SessionExpired
                else -> throw DriveApiException("chunk_put_failed", "HTTP ${resp.code}", resp.code)
            }
        }
    }

    private fun verifyAndBuildResult(
        json: JSONObject,
        localMd5: String,
        totalSize: Long,
    ): DriveUploadResult {
        val driveFileId = json.optString("id")
        val remoteMd5 = json.optString("md5Checksum")
        if (driveFileId.isBlank()) {
            throw DriveApiException("missing_file_id", "Missing id in upload completion response")
        }
        if (remoteMd5.isBlank() || !remoteMd5.equals(localMd5, ignoreCase = true)) {
            throw DriveApiException(
                "md5_mismatch",
                "MD5 mismatch after upload (local=$localMd5 remote=$remoteMd5)",
            )
        }
        return DriveUploadResult(
            driveFileId = driveFileId,
            md5Checksum = remoteMd5,
            uploadedBytes = totalSize,
        )
    }

    private suspend fun executeWithAuthRetry(
        op: String,
        tokenProvider: DriveTokenProvider,
        bytes: Long = 0L,
        requestBuilder: (token: String) -> Request,
    ): Response {
        var token = tokenProvider.getAccessToken()
        var attempt = 0
        while (true) {
            val req = requestBuilder(token)
            val startMs = System.currentTimeMillis()
            val resp = client.newCall(req).execute()
            val elapsedMs = System.currentTimeMillis() - startMs
            DriveLog.http(op, DriveLog.hostOf(req.url), resp.code, bytes, elapsedMs)

            if (resp.code == 401 && attempt == 0) {
                resp.close()
                attempt++
                token = tokenProvider.refreshAccessToken()
                continue
            }
            if (resp.code == 401) {
                resp.close()
                throw DriveApiException("needs_auth", "HTTP 401 after token refresh", 401)
            }
            return resp
        }
    }
}

