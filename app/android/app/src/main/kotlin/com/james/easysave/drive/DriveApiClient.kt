package com.james.easysave.drive

import android.content.ContentResolver
import android.net.Uri
import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.delay
import okhttp3.Dispatcher
import okhttp3.Headers
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.MultipartReader
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.BufferedSink
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.net.ProtocolException
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

interface DriveTokenProvider {
    suspend fun getAccessToken(): String
    suspend fun refreshAccessToken(failedToken: String): String
}

interface DriveUploadSource {
    val totalSize: Long
    fun openInputStream(offset: Long): InputStream
}

class FileUploadSource(private val file: File) : DriveUploadSource {
    override val totalSize: Long get() = file.length()
    override fun openInputStream(offset: Long): InputStream {
        val raf = RandomAccessFile(file, "r")
        raf.seek(offset)
        return object : InputStream() {
            override fun read(): Int = raf.read()
            override fun read(b: ByteArray, off: Int, len: Int): Int = raf.read(b, off, len)
            override fun close() = raf.close()
        }
    }
}

class ContentUriUploadSource(
    private val contentResolver: ContentResolver,
    private val uri: Uri,
    override val totalSize: Long,
) : DriveUploadSource {
    override fun openInputStream(offset: Long): InputStream {
        val stream = contentResolver.openInputStream(uri)
            ?: throw IOException("Unable to open MediaStore content URI")
        var remaining = offset
        val skipBuf = ByteArray(16 * 1024)
        while (remaining > 0) {
            val skipped = stream.skip(remaining)
            if (skipped > 0) {
                remaining -= skipped
            } else {
                val n = stream.read(skipBuf, 0, minOf(skipBuf.size.toLong(), remaining).toInt())
                if (n <= 0) break
                remaining -= n
            }
        }
        return stream
    }
}

class BytesUploadSource(
    private val bytes: ByteArray,
) : DriveUploadSource {
    override val totalSize: Long = bytes.size.toLong()
    override fun openInputStream(offset: Long): InputStream {
        val start = offset.coerceIn(0L, bytes.size.toLong()).toInt()
        return ByteArrayInputStream(bytes, start, bytes.size - start)
    }
}

class DriveApiException(
    val code: String,
    override val message: String,
    val statusCode: Int? = null,
) : Exception(message)data class DriveUploadResult(
    val driveFileId: String,
    val md5Checksum: String,
    val uploadedBytes: Long,
)

data class DriveExistingFile(
    val id: String,
    val size: Long,
    val md5Checksum: String?,
    val name: String? = null,
)

data class DriveStorageQuota(
    val limitBytes: Long?,
    val usageBytes: Long,
    val usageInDriveBytes: Long,
    val usageInDriveTrashBytes: Long,
)

/**
 * OkHttp 5.5.1 based Google Drive REST v3 client implementing:
 * - Hierarchical folder lookup & creation (EasySave/media/<platform> & EasySave/posts)
 *   with SQLite folder ID cache and automatic 404/trashed recovery without duplicates
 * - Storage quota query (about.get?fields=storageQuota)
 * - appProperties assetId deduplication query + files.update on size change
 * - Resumable upload with configurable chunk size (default 8 MiB, slow mode 256 KiB)
 * - Single-pass synchronous MD5 calculation during upload + post-upload verification & delete on mismatch
 * - 401 handling: clearToken(failedToken) -> authorize() -> retry once -> needs_auth
 */
data class DriveFileMetadataResult(
    val status: String, // ok | cloud_not_found | cloud_trashed | cloud_error
    val id: String? = null,
    val trashed: Boolean = false,
    val size: Long? = null,
    val md5Checksum: String? = null,
    val httpCode: Int? = null,
    val createdTime: String? = null,
    val modifiedTime: String? = null,
    val width: Int? = null,
    val height: Int? = null,
)

class DriveApiClient(
    private val client: OkHttpClient = defaultClient(),
    private val apiBaseUrl: HttpUrl = "https://www.googleapis.com".toHttpUrl(),
    private val uploadBaseUrl: HttpUrl = "https://www.googleapis.com/upload".toHttpUrl(),
    private val chunkSizeBytes: Long = DEFAULT_CHUNK_SIZE_BYTES,
    private val rateLimitBackoffMs: List<Long> = DEFAULT_RATE_LIMIT_BACKOFF_MS,
    private val delayFn: suspend (Long) -> Unit = { ms -> delay(ms) },
) {
    companion object {
        private const val OP_REVISIONS = "revisions"

        /** Drive allows no more calls in one batch request. */
        private const val MAX_BATCH = 100
        const val DEFAULT_CHUNK_SIZE_BYTES = 8L * 1024L * 1024L // 8 MiB (multiple of 256 KiB)
        const val SLOW_CHUNK_SIZE_BYTES = 256L * 1024L // 256 KiB
        const val FOLDER_MIME = "application/vnd.google-apps.folder"
        val DEFAULT_BACKOFF_SECONDS = listOf(5L, 15L, 30L, 60L, 120L)
        val DEFAULT_RATE_LIMIT_BACKOFF_MS = listOf(1_000L, 2_000L, 4_000L, 8_000L)
        private val JSON_MEDIA_TYPE = "application/json; charset=UTF-8".toMediaType()
        private val EMPTY_BODY = ByteArray(0).toRequestBody(null, 0, 0)

        fun defaultClient(): OkHttpClient {
            val dispatcher = Dispatcher().apply {
                maxRequests = 64
                maxRequestsPerHost = 16
            }
            return OkHttpClient.Builder()
                .dispatcher(dispatcher)
                .retryOnConnectionFailure(false)
                .connectTimeout(30, TimeUnit.SECONDS)
                .readTimeout(60, TimeUnit.SECONDS)
                .writeTimeout(60, TimeUnit.SECONDS)
                .build()
        }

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

        fun parseRangeNextOffset(rangeHeader: String?): Long {
            if (rangeHeader.isNullOrBlank()) return 0L
            val match = Regex("""bytes=0-(\d+)""").find(rangeHeader.trim()) ?: return 0L
            val end = match.groupValues[1].toLongOrNull() ?: return 0L
            return (end + 1L).coerceAtLeast(0L)
        }

        fun buildMediaAssetId(platform: String, postId: String, itemIndex: Int, role: String): String =
            "$platform:$postId#$itemIndex:$role"

        fun buildMediaAppProperties(
            platform: String,
            postId: String,
            itemIndex: Int,
            role: String = "main",
        ): Map<String, String> = mapOf(
            "assetId" to buildMediaAssetId(platform, postId, itemIndex, role),
            "platform" to platform,
            "postId" to postId,
            "itemIndex" to itemIndex.toString(),
            "role" to role,
            "kind" to "media",
            "schema" to "1",
        )
    }

    suspend fun getStorageQuota(tokenProvider: DriveTokenProvider): DriveStorageQuota {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/about")
            .addQueryParameter("fields", "storageQuota")
            .build()

        executeWithAuthRetry("about_quota", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("about_quota_failed", "HTTP ${resp.code}", resp.code)
            }
            val root = JSONObject(resp.body.string())
            val quota = root.optJSONObject("storageQuota") ?: JSONObject()
            val limitStr = quota.optString("limit", "")
            val limit = if (limitStr.isNotBlank()) limitStr.toLongOrNull() else null
            val usage = quota.optString("usage", "0").toLongOrNull() ?: 0L
            val usageInDrive = quota.optString("usageInDrive", "0").toLongOrNull() ?: 0L
            val usageInDriveTrash = quota.optString("usageInDriveTrash", "0").toLongOrNull() ?: 0L
            return DriveStorageQuota(
                limitBytes = limit,
                usageBytes = usage,
                usageInDriveBytes = usageInDrive,
                usageInDriveTrashBytes = usageInDriveTrash,
            )
        }
    }

    suspend fun findByAssetId(
        assetId: String,
        tokenProvider: DriveTokenProvider,
        kind: String? = null,
    ): DriveExistingFile? = findCopies(assetId, tokenProvider, kind).firstOrNull()

    /** Every file of [assetId] that is not in the trash. */
    suspend fun findCopies(
        assetId: String,
        tokenProvider: DriveTokenProvider,
        kind: String? = null,
    ): List<DriveExistingFile> {
        val escaped = assetId.replace("\\", "\\\\").replace("'", "\\'")
        val kindQuery = if (kind == "thumb") {
            "appProperties has { key='kind' and value='thumb' }"
        } else {
            "not appProperties has { key='kind' and value='thumb' }"
        }
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter(
                "q",
                "appProperties has { key='assetId' and value='$escaped' } and trashed=false and $kindQuery",
            )
            .addQueryParameter("fields", "files(id,size,md5Checksum,name)")
            .addQueryParameter("spaces", "drive")
            .addQueryParameter("pageSize", "20")
            .build()

        executeWithAuthRetry("asset_query", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("asset_query_failed", "HTTP ${resp.code}", resp.code)
            }
            val files = JSONObject(resp.body.string()).optJSONArray("files") ?: JSONArray()
            return (0 until files.length()).map(files::getJSONObject).mapNotNull { obj ->
                val id = obj.optString("id").ifBlank { return@mapNotNull null }
                val size = obj.optString("size", "0").toLongOrNull() ?: 0L
                val md5 = obj.optString("md5Checksum", "").takeIf { it.isNotBlank() }
                DriveExistingFile(id = id, size = size, md5Checksum = md5, name = obj.optString("name"))
            }
        }
    }

    /**
     * What [getFileMetadata] says about the state of each file, asked in one
     * request per 100 files. Anything Drive did not answer is `cloud_error`.
     */
    suspend fun getFileStates(fileIds: Collection<String>, tokenProvider: DriveTokenProvider): Map<String, String> {
        val states = mutableMapOf<String, String>()
        for (ids in fileIds.distinct().chunked(MAX_BATCH)) {
            if (ids.size > 1) states += batchFileStates(ids, tokenProvider)
            for (id in ids) {
                if (id !in states) states[id] = getFileMetadata(id, tokenProvider).status
            }
        }
        return states
    }

    /** Leaves out the files that have to be asked for one by one. */
    private suspend fun batchFileStates(ids: List<String>, tokenProvider: DriveTokenProvider): Map<String, String> {
        val body = MultipartBody.Builder().setType("multipart/mixed".toMediaType()).apply {
            ids.forEachIndexed { index, id ->
                val path = apiBaseUrl.newBuilder().addPathSegments("drive/v3/files").addPathSegment(id)
                    .addQueryParameter("fields", "id,trashed").build()
                addPart(
                    Headers.headersOf("Content-ID", "<copy$index>"),
                    "GET ${path.encodedPath}?${path.encodedQuery} HTTP/1.1\r\n\r\n".toByteArray()
                        .toRequestBody("application/http".toMediaType()),
                )
            }
        }.build()
        val failed = ids.associateWith { "cloud_error" }
        return try {
            executeWithAuthRetry("copy_batch", tokenProvider) { token ->
                Request.Builder()
                    .url(apiBaseUrl.newBuilder().addPathSegments("batch/drive/v3").build())
                    .header("Authorization", "Bearer $token")
                    .post(body)
                    .build()
            }.use { resp ->
                if (resp.code == 400 || resp.code == 404) return emptyMap()
                if (!resp.isSuccessful) return failed
                val states = mutableMapOf<String, String>()
                try {
                    MultipartReader(resp.body).use { reader ->
                        while (true) {
                            val part = reader.nextPart() ?: break
                            val index = Regex("copy(\\d+)").find(part.headers["Content-ID"].orEmpty())
                                ?.groupValues?.get(1)?.toIntOrNull()
                            val id = index?.let(ids::getOrNull) ?: continue
                            val text = part.body.readUtf8()
                            val code = Regex("^HTTP/\\S+ (\\d{3})").find(text)?.groupValues?.get(1)?.toInt()
                            when (code) {
                                200 -> {
                                    val file = JSONObject(text.substring(text.indexOf('{')))
                                    states[id] = if (file.getBoolean("trashed")) "cloud_trashed" else "ok"
                                }
                                404 -> states[id] = "cloud_not_found"
                                null, 401 -> Unit
                                else -> states[id] = "cloud_error"
                            }
                        }
                    }
                } catch (_: ProtocolException) {
                } catch (_: JSONException) {
                } catch (_: IndexOutOfBoundsException) {
                }
                states
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            failed
        }
    }

    /**
     * Fetches lightweight metadata for a single Drive file by [fileId] (state, size, MD5 and times).
     * Used by free-space preflight to confirm the cloud copy is intact and not trashed.
     */
    suspend fun getFileMetadata(
        fileId: String,
        tokenProvider: DriveTokenProvider,
    ): DriveFileMetadataResult {
        val trimmed = fileId.trim()
        if (trimmed.isEmpty()) {
            return DriveFileMetadataResult(status = "cloud_not_found")
        }
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addPathSegment(trimmed)
            .addQueryParameter("fields", 
                "id,trashed,size,md5Checksum,createdTime,modifiedTime," +
                    "imageMediaMetadata(width,height),videoMediaMetadata(width,height)",
            )
            .build()
        return try {
            executeWithAuthRetry("free_verify", tokenProvider) { token ->
                Request.Builder()
                    .url(url)
                    .header("Authorization", "Bearer $token")
                    .get()
                    .build()
            }.use { resp ->
                if (resp.code == 404) {
                    return DriveFileMetadataResult(status = "cloud_not_found", httpCode = 404)
                }
                if (!resp.isSuccessful) {
                    return DriveFileMetadataResult(status = "cloud_error", httpCode = resp.code)
                }
                val obj = JSONObject(resp.body.string())
                val id = obj.optString("id").trim().takeIf { it.isNotEmpty() }
                val trashed = obj.optBoolean("trashed", false)
                if (trashed) {
                    return DriveFileMetadataResult(
                        status = "cloud_trashed",
                        id = id,
                        trashed = true,
                        httpCode = resp.code,
                    )
                }
                val size = if (obj.has("size") && !obj.isNull("size")) {
                    obj.optString("size", "").trim().toLongOrNull()
                } else {
                    null
                }
                val md5 = obj.optString("md5Checksum", "").trim().takeIf { it.isNotEmpty() }
                val frame = obj.optJSONObject("imageMediaMetadata") ?: obj.optJSONObject("videoMediaMetadata")
                DriveFileMetadataResult(
                    status = "ok",
                    id = id ?: trimmed,
                    trashed = false,
                    size = size,
                    md5Checksum = md5,
                    httpCode = resp.code,
                    createdTime = obj.optString("createdTime").takeIf { it.isNotBlank() },
                    modifiedTime = obj.optString("modifiedTime").takeIf { it.isNotBlank() },
                    width = frame?.optInt("width")?.takeIf { it > 0 },
                    height = frame?.optInt("height")?.takeIf { it > 0 },
                )
            }
        } catch (ce: kotlinx.coroutines.CancellationException) {
            throw ce
        } catch (e: DriveApiException) {
            DriveFileMetadataResult(status = "cloud_error", httpCode = e.statusCode)
        } catch (_: Throwable) {
            DriveFileMetadataResult(status = "cloud_error")
        }
    }

    suspend fun deleteFile(
        fileId: String,
        tokenProvider: DriveTokenProvider,
    ) {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addPathSegment(fileId)
            .build()
        executeWithAuthRetry("file_delete", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .delete()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful && resp.code != 404) {
                throw DriveApiException("file_delete_failed", "HTTP ${resp.code}", resp.code)
            }
        }
    }

    suspend fun trashByAssetId(assetId: String, tokenProvider: DriveTokenProvider): Int {
        val post = assetId.startsWith("post:")
        val property = if (post) "postKey" else "assetId"
        val target = if (post) assetId.removePrefix("post:") else assetId
        val escaped = target.replace("\\", "\\\\").replace("'", "\\'")
        val kindFilter = if (post) " and appProperties has { key='kind' and value='post' }" else ""
        val ids = linkedSetOf<String>()
        var pageToken: String? = null
        do {
            val url = apiBaseUrl.newBuilder()
                .addPathSegments("drive/v3/files")
                .addQueryParameter("q", "appProperties has { key='$property' and value='$escaped' } and trashed=false$kindFilter")
                .addQueryParameter("fields", "nextPageToken,files(id)")
                .addQueryParameter("spaces", "drive")
                .apply { pageToken?.let { addQueryParameter("pageToken", it) } }
                .build()
            executeWithAuthRetry("cloud_delete_list", tokenProvider) { token ->
                Request.Builder().url(url).header("Authorization", "Bearer $token").build()
            }.use { response ->
                if (!response.isSuccessful) {
                    throw DriveApiException("cloud_delete_list_failed", "HTTP ${response.code}", response.code)
                }
                val json = JSONObject(response.body.string())
                val files = json.optJSONArray("files") ?: JSONArray()
                for (index in 0 until files.length()) {
                    files.getJSONObject(index).optString("id").takeIf(String::isNotBlank)?.let(ids::add)
                }
                pageToken = json.optString("nextPageToken").takeIf(String::isNotBlank)
            }
        } while (pageToken != null)

        var count = 0
        for (id in ids) {
            val url = apiBaseUrl.newBuilder().addPathSegments("drive/v3/files").addPathSegment(id).build()
            executeWithAuthRetry("cloud_delete", tokenProvider) { token ->
                Request.Builder().url(url)
                    .header("Authorization", "Bearer $token")
                    .patch("""{"trashed":true}""".toRequestBody(JSON_MEDIA_TYPE))
                    .build()
            }.use { response ->
                if (!response.isSuccessful && response.code != 404 && response.code != 410) {
                    throw DriveApiException("cloud_delete_failed", "HTTP ${response.code}", response.code)
                }
                if (response.isSuccessful) count++
            }
        }
        return count
    }

    // ---- P1-4 reconciliation (Drive Changes API) ----

    /** A media/post file as it exists on Drive (subset of fields used for reconciliation). */
    data class DriveRemoteMedia(
        val assetId: String,
        val fileId: String,
        val size: Long,
        val md5Checksum: String?,
        val trashed: Boolean,
        val kind: String = "media",
        val props: Map<String, String> = emptyMap(),
        val modifiedTime: String? = null,
    )

    /**
     * One `changes.list` entry. `removed = true` means the file is gone for
     * good (emptied trash) and Drive sends no `file` object at all, so it must
     * be carried separately from [file].
     */
    data class DriveChange(
        val fileId: String,
        val removed: Boolean,
        val file: DriveRemoteMedia?,
    ) {
        val assetId: String? get() = file?.assetId
        val trashed: Boolean get() = removed || (file?.trashed == true)
        val size: Long get() = file?.size ?: 0L
        val md5Checksum: String? get() = file?.md5Checksum

        /** Asset id when the change names one, otherwise the raw Drive file id. */
        val logKey: String get() = assetId?.takeIf { it.isNotBlank() } ?: fileId
    }

    data class ChangesPage(
        val changes: List<DriveChange>,
        val nextPageToken: String?,
        val newStartPageToken: String?,
    )

    /** Returns the Drive changes start page token to seed incremental reconciliation. */
    suspend fun getStartPageToken(tokenProvider: DriveTokenProvider): String? {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/changes/startPageToken")
            .addQueryParameter("fields", "startPageToken")
            .build()
        executeWithAuthRetry("changes_start_token", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("changes_start_token_failed", "HTTP ${resp.code}", resp.code)
            }
            return JSONObject(resp.body.string()).optString("startPageToken").takeIf { it.isNotBlank() }
        }
    }

    /**
     * Full baseline: every EasySave-created media file (`appProperties.kind=media`),
     * paged. Fields limited to id / appProperties / size / md5Checksum / trashed.
     */
    suspend fun listMediaFilesBaseline(tokenProvider: DriveTokenProvider): List<DriveRemoteMedia> =
        listFilesByKind(kind = "media", op = "media_baseline", tokenProvider = tokenProvider)

    /**
     * Lists every EasySave-created post metadata JSON (`appProperties.kind=post`),
     * paged and read-only.
     */
    suspend fun listPostFiles(tokenProvider: DriveTokenProvider): List<DriveRemoteMedia> =
        listFilesByKind(kind = "post", op = "post_baseline", tokenProvider = tokenProvider)

    /** Modification times of every stored version of a file. Reads the list only, never content. */
    suspend fun listRevisionTimes(fileId: String, tokenProvider: DriveTokenProvider): List<String> {
        val out = mutableListOf<String>()
        var pageToken: String? = null
        do {
            val builder = apiBaseUrl.newBuilder()
                .addPathSegments("drive/v3/files")
                .addPathSegment(fileId)
                .addPathSegment("revisions")
                .addQueryParameter("fields", "nextPageToken,revisions(modifiedTime)")
                .addQueryParameter("pageSize", "1000")
            if (pageToken != null) builder.addQueryParameter("pageToken", pageToken)
            val url = builder.build()
            executeWithAuthRetry(OP_REVISIONS, tokenProvider) { token ->
                Request.Builder().url(url).header("Authorization", "Bearer $token").get().build()
            }.use { resp ->
                if (!resp.isSuccessful) throw DriveApiException("revisions_failed", "HTTP ${resp.code}", resp.code)
                val root = JSONObject(resp.body.string())
                val list = root.optJSONArray("revisions")
                for (i in 0 until (list?.length() ?: 0)) out.add(list!!.getJSONObject(i).optString("modifiedTime"))
                pageToken = root.optString("nextPageToken").takeIf { it.isNotBlank() }
            }
        } while (pageToken != null)
        return out
    }

    private suspend fun listFilesByKind(
        kind: String,
        op: String,
        tokenProvider: DriveTokenProvider,
    ): List<DriveRemoteMedia> {
        val out = mutableListOf<DriveRemoteMedia>()
        var pageToken: String? = null
        do {
            val builder = apiBaseUrl.newBuilder()
                .addPathSegments("drive/v3/files")
                .addQueryParameter(
                    "q",
                    "appProperties has { key='kind' and value='$kind' } and trashed=false",
                )
                .addQueryParameter(
                    "fields",
                    "nextPageToken,files(id,appProperties,size,md5Checksum,trashed,modifiedTime)",
                )
                .addQueryParameter("spaces", "drive")
                .addQueryParameter("pageSize", "1000")
            if (pageToken != null) builder.addQueryParameter("pageToken", pageToken)
            val url = builder.build()
            executeWithAuthRetry(op, tokenProvider) { token ->
                Request.Builder()
                    .url(url)
                    .header("Authorization", "Bearer $token")
                    .get()
                    .build()
            }.use { resp ->
                if (!resp.isSuccessful) {
                    throw DriveApiException("${op}_failed", "HTTP ${resp.code}", resp.code)
                }
                val root = JSONObject(resp.body.string())
                parseRemoteFiles(root.optJSONArray("files"), out)
                pageToken = root.optString("nextPageToken").takeIf { it.isNotBlank() }
            }
        } while (pageToken != null)
        return out
    }

    /**
     * Downloads a small UTF-8 file (e.g. `posts/<platform>_<postId>.json`) via
     * `files.get?alt=media`. Read-only and bounded by [maxBytes].
     */
    suspend fun downloadFileText(
        fileId: String,
        tokenProvider: DriveTokenProvider,
        maxBytes: Long = 2L * 1024L * 1024L,
    ): String {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addPathSegment(fileId)
            .addQueryParameter("alt", "media")
            .build()
        executeWithAuthRetry("file_download_text", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("file_download_failed", "HTTP ${resp.code}", resp.code)
            }
            val body = resp.body
            val contentLen = body.contentLength()
            if (contentLen > maxBytes) {
                throw DriveApiException("file_too_large", "Payload exceeds $maxBytes bytes", resp.code)
            }
            val out = java.io.ByteArrayOutputStream()
            val buf = ByteArray(8192)
            body.byteStream().use { input ->
                var total = 0L
                while (true) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    total += n
                    if (total > maxBytes) {
                        throw DriveApiException("file_too_large", "Payload exceeds $maxBytes bytes", resp.code)
                    }
                    out.write(buf, 0, n)
                }
            }
            return String(out.toByteArray(), StandardCharsets.UTF_8)
        }
    }

    /** Incremental changes since [pageToken]. Returns changed media/post files + a new token. */
    suspend fun listChanges(
        pageToken: String,
        tokenProvider: DriveTokenProvider,
    ): ChangesPage {
        val out = mutableListOf<DriveChange>()
        var newStartPageToken: String? = null
        var next: String? = pageToken
        while (next != null) {
            val url = apiBaseUrl.newBuilder()
                .addPathSegments("drive/v3/changes")
                .addQueryParameter("pageToken", next)
                // build 110: `removed` must be requested explicitly — Drive sends
                // no `file` object for a permanently deleted file, so without it
                // the deletion is silently dropped and "立即检查" reports
                // missing=0.
                .addQueryParameter(
                    "fields",
                    "nextPageToken,newStartPageToken," +
                        "changes(removed,fileId,file(id,trashed,size,md5Checksum,modifiedTime,appProperties))",
                )
                .addQueryParameter("spaces", "drive")
                .addQueryParameter("pageSize", "1000")
                .build()
            executeWithAuthRetry("changes_list", tokenProvider) { token ->
                Request.Builder()
                    .url(url)
                    .header("Authorization", "Bearer $token")
                    .get()
                    .build()
            }.use { resp ->
                if (!resp.isSuccessful) {
                    throw DriveApiException("changes_list_failed", "HTTP ${resp.code}", resp.code)
                }
                val root = JSONObject(resp.body.string())
                val changes = root.optJSONArray("changes")
                if (changes != null) {
                    for (i in 0 until changes.length()) {
                        val change = changes.optJSONObject(i) ?: continue
                        val removed = change.optBoolean("removed", false)
                        val file = change.optJSONObject("file")
                        val fileId = change.optString("fileId")
                            .takeIf { it.isNotBlank() }
                            ?: file?.optString("id").orEmpty()
                        if (fileId.isBlank()) continue
                        val parsed = if (file != null) parseRemoteFile(file) else null
                        out.add(DriveChange(fileId = fileId, removed = removed, file = parsed))
                    }
                }
                newStartPageToken = root.optString("newStartPageToken").takeIf { it.isNotBlank() }
                next = root.optString("nextPageToken").takeIf { it.isNotBlank() }
            }
        }
        return ChangesPage(out, nextPageToken = null, newStartPageToken = newStartPageToken)
    }

    private fun parseRemoteFiles(files: JSONArray?, out: MutableList<DriveRemoteMedia>) {
        if (files == null) return
        for (i in 0 until files.length()) {
            val obj = files.optJSONObject(i) ?: continue
            val parsed = parseRemoteFile(obj) ?: continue
            out.add(parsed)
        }
    }

    private fun parseRemoteFile(obj: JSONObject): DriveRemoteMedia? {
        val props = obj.optJSONObject("appProperties") ?: return null
        val assetId = props.optString("assetId")
        val postKey = props.optString("postKey")
        val kind = props.optString("kind")
        // Media files carry assetId; post JSON files carry postKey (kind=post).
        val key = assetId.takeIf { it.isNotBlank() } ?: postKey.takeIf { it.isNotBlank() } ?: return null
        if (kind.isNotBlank() && kind != "media" && kind != "post") return null
        val fileId = obj.optString("id")
        if (fileId.isBlank()) return null
        val size = obj.optString("size", "0").toLongOrNull() ?: 0L
        val md5 = obj.optString("md5Checksum", "").takeIf { it.isNotBlank() }
        val modifiedTime = obj.optString("modifiedTime", "").takeIf { it.isNotBlank() }
        val propMap = LinkedHashMap<String, String>()
        val names = props.keys()
        while (names.hasNext()) {
            val name = names.next()
            propMap[name] = props.optString(name)
        }
        return DriveRemoteMedia(
            assetId = key,
            fileId = fileId,
            size = size,
            md5Checksum = md5,
            trashed = obj.optBoolean("trashed", false),
            kind = kind.ifBlank { if (assetId.isNotBlank()) "media" else "post" },
            props = propMap,
            modifiedTime = modifiedTime,
        )
    }

    /** Finds the post JSON for [postKey] (appProperties kind=post), or null. */
    suspend fun findPostByPostKey(
        postKey: String,
        tokenProvider: DriveTokenProvider,
    ): DriveExistingFile? {
        val escaped = postKey.replace("'", "\\'")
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter(
                "q",
                "appProperties has { key='postKey' and value='$escaped' } and " +
                    "appProperties has { key='kind' and value='post' } and trashed=false",
            )
            .addQueryParameter("fields", "files(id,size,md5Checksum)")
            .addQueryParameter("spaces", "drive")
            .addQueryParameter("pageSize", "1")
            .build()
        executeWithAuthRetry("post_query", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("post_query_failed", "HTTP ${resp.code}", resp.code)
            }
            val files = JSONObject(resp.body.string()).optJSONArray("files") ?: JSONArray()
            if (files.length() == 0) return null
            val obj = files.getJSONObject(0)
            val id = obj.optString("id")
            if (id.isBlank()) return null
            val size = obj.optString("size", "0").toLongOrNull() ?: 0L
            val md5 = obj.optString("md5Checksum", "").takeIf { it.isNotBlank() }
            return DriveExistingFile(id = id, size = size, md5Checksum = md5)
        }
    }

    /**
     * Creates or updates `posts/<platform>_<postId>.json` by [postKey] (never a
     * duplicate): existing -> files.update on the same driveFileId, otherwise a
     * new file in the posts folder. appProperties = kind=post, postKey, schema=2.
     * Nothing is written when the file on Drive already has this content.
     */
    suspend fun upsertPost(
        postKey: String,
        json: String,
        fileName: String,
        tokenProvider: DriveTokenProvider,
        folderCache: DriveFolderCache? = null,
        networkChecker: NetworkCapabilityChecker? = null,
        waitForNetwork: (suspend () -> Unit)? = null,
        updateOnly: Boolean = false,
    ): DriveUploadResult {
        val bytes = json.toByteArray(StandardCharsets.UTF_8)
        val existing = findPostByPostKey(postKey, tokenProvider)
        if (updateOnly && existing == null) throw DriveApiException("post_missing", "Post no longer exists")
        if (existing?.md5Checksum != null) {
            val md5 = driveSourceMd5(BytesUploadSource(bytes))
            if (existing.md5Checksum.equals(md5, ignoreCase = true)) {
                DriveLog.d("[DRIVE] post_unchanged post=${DriveLog.shortHash(postKey)} bytes=${bytes.size}")
                return DriveUploadResult(existing.id, md5, bytes.size.toLong())
            }
        }
        val folderId = if (existing == null) {
            ensurePostsFolder(tokenProvider, folderCache, verifyCached = true)
        } else {
            "" // files.update keeps the original parent
        }
        val props = mapOf(
            "assetId" to "post:$postKey",
            "kind" to "post",
            "postKey" to postKey,
            "schema" to NativePostJsonBuilder.SCHEMA.toString(),
        )
        return uploadSourceResumable(
            uploadId = "post:$postKey",
            source = BytesUploadSource(bytes),
            sourceLabel = "post:$postKey",
            fileName = fileName,
            mimeType = "application/json",
            folderId = folderId,
            assetId = "post:$postKey",
            tokenProvider = tokenProvider,
            appProperties = props,
            existingFileId = existing?.id,
            networkChecker = networkChecker,
            waitForNetwork = waitForNetwork,
        )
    }

    suspend fun isFolderValid(
        folderId: String,
        tokenProvider: DriveTokenProvider,
    ): Boolean {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addPathSegment(folderId)
            .addQueryParameter("fields", "id,trashed")
            .build()

        executeWithAuthRetry("folder_verify", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (resp.code == 404) return false
            if (!resp.isSuccessful) {
                throw DriveApiException("folder_verify_failed", "HTTP ${resp.code}", resp.code)
            }
            val json = JSONObject(resp.body.string())
            return !json.optBoolean("trashed", false) && json.optString("id").isNotBlank()
        }
    }

    suspend fun ensureFolder(
        folderName: String,
        tokenProvider: DriveTokenProvider,
        parentId: String? = null,
        folderCache: DriveFolderCache? = null,
        verifyCached: Boolean = false,
    ): String {
        val parentKey = parentId ?: "root"
        val cacheKey = "$parentKey/$folderName"
        val cached = folderCache?.getFolderId(cacheKey)
        if (!cached.isNullOrBlank()) {
            if (!verifyCached || isFolderValid(cached, tokenProvider)) {
                return cached
            }
            folderCache.deleteFolderId(cacheKey)
        }

        val escapedName = folderName.replace("'", "\\'")
        val query = buildString {
            append("name='$escapedName' and mimeType='$FOLDER_MIME' and trashed=false")
            if (!parentId.isNullOrBlank()) {
                val escapedParent = parentId.replace("'", "\\'")
                append(" and '$escapedParent' in parents")
            }
        }
        val searchUrl = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter("q", query)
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
                if (id.isNotBlank()) {
                    folderCache?.putFolderId(cacheKey, id, parentKey, folderName)
                    return id
                }
            }
        }

        val createUrl = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter("fields", "id")
            .build()
        val payload = JSONObject().apply {
            put("name", folderName)
            put("mimeType", FOLDER_MIME)
            if (!parentId.isNullOrBlank()) {
                put("parents", JSONArray().put(parentId))
            }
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
            folderCache?.putFolderId(cacheKey, id, parentKey, folderName)
            return id
        }
    }

    suspend fun ensureMediaFolderPath(
        platform: String,
        tokenProvider: DriveTokenProvider,
        folderCache: DriveFolderCache? = null,
        verifyCached: Boolean = false,
    ): String {
        val rootId = ensureFolder("EasySave", tokenProvider, null, folderCache, verifyCached)
        val mediaId = ensureFolder("media", tokenProvider, rootId, folderCache, verifyCached)
        return ensureFolder(platform, tokenProvider, mediaId, folderCache, verifyCached)
    }

    internal data class FolderChild(val id: String, val name: String, val mimeType: String)
    internal data class FolderPage(val children: List<FolderChild>, val nextPageToken: String?)

    internal suspend fun listFolderChildren(
        folderId: String,
        tokenProvider: DriveTokenProvider,
        pageToken: String? = null,
        filter: String? = null,
    ): FolderPage {
        val query = "'${folderId.replace("'", "\\'")}' in parents" +
            (filter?.let { " and $it" } ?: "")
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter("q", query)
            .addQueryParameter("fields", "nextPageToken,files(id,name,mimeType)")
            .addQueryParameter("pageSize", "50")
            .apply { pageToken?.let { addQueryParameter("pageToken", it) } }
            .build()
        return executeWithAuthRetry("layout_list", tokenProvider) { token ->
            Request.Builder().url(url).header("Authorization", "Bearer $token").build()
        }.use { response ->
            if (!response.isSuccessful) {
                throw DriveApiException("layout_list_failed", "HTTP ${response.code}", response.code)
            }
            val body = JSONObject(response.body.string())
            val files = body.optJSONArray("files") ?: JSONArray()
            FolderPage(
                (0 until files.length()).map { index ->
                    val file = files.getJSONObject(index)
                    FolderChild(file.getString("id"), file.optString("name"), file.optString("mimeType"))
                },
                body.optString("nextPageToken").takeIf { it.isNotBlank() },
            )
        }
    }

    internal suspend fun moveFile(
        fileId: String,
        oldParent: String,
        newParent: String,
        tokenProvider: DriveTokenProvider,
    ) {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addPathSegment(fileId)
            .addQueryParameter("addParents", newParent)
            .addQueryParameter("removeParents", oldParent)
            .addQueryParameter("fields", "id,parents")
            .build()
        executeWithAuthRetry("layout_move", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .patch("{}".toRequestBody(JSON_MEDIA_TYPE))
                .build()
        }.use { response ->
            if (!response.isSuccessful) {
                throw DriveApiException("layout_move_failed", "HTTP ${response.code}", response.code)
            }
        }
    }

    suspend fun ensurePostsFolder(
        tokenProvider: DriveTokenProvider,
        folderCache: DriveFolderCache? = null,
        verifyCached: Boolean = false,
    ): String {
        val rootId = ensureFolder("EasySave", tokenProvider, null, folderCache, verifyCached)
        return ensureFolder("posts", tokenProvider, rootId, folderCache, verifyCached)
    }

    internal suspend fun ensureThumbFolderPath(
        platform: String,
        tokenProvider: DriveTokenProvider,
        cache: DriveFolderCache,
    ): String {
        val root = ensureFolder("EasySave", tokenProvider, folderCache = cache)
        val thumbs = ensureFolder("thumbs", tokenProvider, root, cache)
        return ensureFolder(platform, tokenProvider, thumbs, cache)
    }

    internal suspend fun downloadThumbFile(fileId: String, tokens: DriveTokenProvider): ByteArray? {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files").addPathSegment(fileId)
            .addQueryParameter("alt", "media").build()
        return readThumbResponse(executeWithAuthRetry("thumb_download", tokens) { token ->
            Request.Builder().url(url).header("Authorization", "Bearer $token").build()
        })
    }

    internal suspend fun downloadDriveThumbnailLink(
        mediaId: String,
        tokens: DriveTokenProvider,
    ): ByteArray? {
        val metadata = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files").addPathSegment(mediaId)
            .addQueryParameter("fields", "thumbnailLink").build()
        val raw = executeWithAuthRetry("thumb_link_metadata", tokens) { token ->
            Request.Builder().url(metadata).header("Authorization", "Bearer $token").build()
        }.use { response ->
            if (!response.isSuccessful) return null
            JSONObject(response.body.string()).optString("thumbnailLink")
        }
        val link = raw.toHttpUrlOrNull() ?: return null
        val apiHost = link.host == "googleapis.com" || link.host.endsWith(".googleapis.com")
        val imageHost = link.host == "googleusercontent.com" || link.host.endsWith(".googleusercontent.com")
        if (!link.isHttps || (!apiHost && !imageHost)) return null
        val request = Request.Builder().url(link)
        if (apiHost) request.header("Authorization", "Bearer ${tokens.getAccessToken()}")
        val noRedirect = client.newBuilder().followRedirects(false).followSslRedirects(false).build()
        return readThumbResponse(noRedirect.newCall(request.build()).execute())
    }

    private fun readThumbResponse(response: Response): ByteArray? = response.use {
        if (!it.isSuccessful) {
            throw DriveApiException("thumb_download_failed", "HTTP ${it.code}", it.code)
        }
        val source = it.body.source()
        val maxBytes = 2L * 1024 * 1024
        if (source.request(maxBytes + 1)) return null
        val bytes = source.readByteArray()
        bytes.takeIf { data -> data.isNotEmpty() && it.header("Content-Type")?.startsWith("image/") == true }
    }

    suspend fun listFolderFilesCount(
        folderId: String,
        tokenProvider: DriveTokenProvider,
    ): Pair<Int, Int> {
        val url = apiBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
            .addQueryParameter("q", "'${folderId.replace("'", "\\'")}' in parents and trashed=false")
            .addQueryParameter("fields", "files(id)")
            .addQueryParameter("pageSize", "100")
            .addQueryParameter("spaces", "drive")
            .build()

        executeWithAuthRetry("folder_list", tokenProvider) { token ->
            Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .get()
                .build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                throw DriveApiException("folder_list_failed", "HTTP ${resp.code}", resp.code)
            }
            val body = resp.body.string()
            val files = JSONObject(body).optJSONArray("files") ?: JSONArray()
            return resp.code to files.length()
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
        appProperties: Map<String, String> = emptyMap(),
        existingFileId: String? = null,
        folderRecovery: (suspend () -> String)? = null,
        chunkSizeBytesOverride: Long? = null,
        chunkDelayMs: Long = 0L,
        networkChecker: NetworkCapabilityChecker? = null,
        waitForNetwork: (suspend () -> Unit)? = null,
        backoffSeconds: List<Long> = DEFAULT_BACKOFF_SECONDS,
        onProgress: ((uploadedBytes: Long, totalBytes: Long, chunkIndex: Int, totalChunks: Int) -> Unit)? = null,
        onStateChanged: ((state: DriveUploadState, uploadedBytes: Long, totalBytes: Long) -> Unit)? = null,
    ): DriveUploadResult {
        if (!file.isFile) {
            throw DriveApiException("file_not_found", "本地文件不存在")
        }
        return uploadSourceResumable(
            uploadId = uploadId,
            source = FileUploadSource(file),
            sourceLabel = file.absolutePath,
            fileName = fileName,
            mimeType = mimeType,
            folderId = folderId,
            assetId = assetId,
            tokenProvider = tokenProvider,
            store = store,
            appProperties = appProperties,
            existingFileId = existingFileId,
            folderRecovery = folderRecovery,
            chunkSizeBytesOverride = chunkSizeBytesOverride,
            chunkDelayMs = chunkDelayMs,
            networkChecker = networkChecker,
            waitForNetwork = waitForNetwork,
            backoffSeconds = backoffSeconds,
            onProgress = onProgress,
            onStateChanged = onStateChanged,
        )
    }

    /** An update session names its target: `.../files/<id>?uploadType=...`. */
    internal fun updatesExistingFile(sessionUri: String?): Boolean =
        sessionUri?.substringBefore('?')?.substringAfter("/drive/v3/files/", "")?.isNotBlank() == true

    /**
     * Uploads any [DriveUploadSource] (e.g. MediaStore content URI or File) using Drive resumable upload.
     * Computes local MD5 synchronously in a single pass during upload without re-reading the entire file.
     * Deletes the uploaded Drive file if post-upload md5Checksum verification fails.
     */
    suspend fun uploadSourceResumable(
        uploadId: String,
        source: DriveUploadSource,
        sourceLabel: String,
        fileName: String,
        mimeType: String,
        folderId: String,
        assetId: String?,
        tokenProvider: DriveTokenProvider,
        store: DriveSessionStore? = null,
        appProperties: Map<String, String> = emptyMap(),
        existingFileId: String? = null,
        initialSessionUri: String? = null,
        folderRecovery: (suspend () -> String)? = null,
        chunkSizeBytesOverride: Long? = null,
        chunkDelayMs: Long = 0L,
        networkChecker: NetworkCapabilityChecker? = null,
        waitForNetwork: (suspend () -> Unit)? = null,
        backoffSeconds: List<Long> = DEFAULT_BACKOFF_SECONDS,
        onProgress: ((uploadedBytes: Long, totalBytes: Long, chunkIndex: Int, totalChunks: Int) -> Unit)? = null,
        onStateChanged: ((state: DriveUploadState, uploadedBytes: Long, totalBytes: Long) -> Unit)? = null,
        onSessionCreated: ((sessionUri: String) -> Unit)? = null,
        onVerifying: (() -> Unit)? = null,
    ): DriveUploadResult {
        // Media on Drive may be the only original left: it is never replaced.
        // Only the app's own post data is updated in place.
        if (appProperties["kind"] == DriveUploadJob.KIND_MEDIA &&
            (!existingFileId.isNullOrBlank() || updatesExistingFile(initialSessionUri))
        ) {
            throw DriveApiException("overwrite_blocked", "Media on Drive is never replaced")
        }
        val effectiveChunkSize = (chunkSizeBytesOverride ?: chunkSizeBytes).coerceAtLeast(1L)
        val totalSize = source.totalSize
        val totalChunks = if (totalSize == 0L) 1 else ((totalSize + effectiveChunkSize - 1L) / effectiveChunkSize).toInt()
        val existing = store?.get(uploadId)

        var targetFolderId = folderId
        var folderRecoveredOnce = false
        // build 111: a COMPLETED session resolves to the file it produced; if
        // that file was trashed afterwards, reusing the session would "verify"
        // against the trashed file. Never resume a completed session.
        var sessionUri = initialSessionUri?.takeIf { it.isNotBlank() }
            ?: existing?.sessionUri?.takeIf { it.isNotBlank() && existing.state != DriveUploadState.COMPLETED }
        var offset = 0L
        var retryCount = 0
        var needsOffsetProbe = sessionUri != null
        // build 111: verify() rejecting a trashed result (see verifyAndBuildResult)
        // drops the session and re-creates it once, uploading from zero.
        var discardedTrashedSession = false

        // Single-pass incremental MD5 state
        val md5Digest = MessageDigest.getInstance("MD5")
        var md5DigestedBytes = 0L
        var cachedLocalMd5: String? = null

        fun catchUpMd5IfNeeded(targetOffset: Long) {
            if (targetOffset <= md5DigestedBytes) return
            val buf = ByteArray(64 * 1024)
            source.openInputStream(md5DigestedBytes).use { input ->
                var left = targetOffset - md5DigestedBytes
                while (left > 0) {
                    val n = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (n <= 0) break
                    md5Digest.update(buf, 0, n)
                    md5DigestedBytes += n
                    left -= n
                }
            }
        }

        fun finalizeLocalMd5(): String {
            cachedLocalMd5?.let { return it }
            catchUpMd5IfNeeded(totalSize)
            return md5Digest.digest().joinToString("") { "%02x".format(it) }.also {
                cachedLocalMd5 = it
            }
        }

        val mergedProps = LinkedHashMap<String, String>().apply {
            if (!assetId.isNullOrBlank()) put("assetId", assetId)
            putAll(appProperties)
        }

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
                    localPath = sourceLabel,
                    fileName = fileName,
                    mimeType = mimeType,
                    folderId = targetFolderId,
                    assetId = assetId ?: mergedProps["assetId"],
                    fileSize = totalSize,
                    localMd5 = cachedLocalMd5 ?: "",
                    sessionUri = currentUri,
                    uploadedBytes = uploaded,
                    state = state,
                    driveFileId = driveFileId,
                    errorMessage = error,
                    updatedAt = System.currentTimeMillis(),
                ),
            )
        }

        suspend fun handleTransientFailure(op: String, errorClass: String) {
            val validated = networkChecker?.isDefaultNetworkValidated() ?: true
            if (!validated) {
                DriveLog.retry(op, errorClass, "waiting_network", offset, totalSize)
                persist(DriveUploadState.WAITING_NETWORK, sessionUri, offset, null, "network_unavailable")
                onStateChanged?.invoke(DriveUploadState.WAITING_NETWORK, offset, totalSize)
                waitForNetwork?.invoke()
                needsOffsetProbe = sessionUri != null
                persist(DriveUploadState.RUNNING, sessionUri, offset, null, null)
                onStateChanged?.invoke(DriveUploadState.RUNNING, offset, totalSize)
                return
            }
            if (retryCount < backoffSeconds.size) {
                retryCount++
                DriveLog.retry(op, errorClass, "retry_$retryCount", offset, totalSize)
                delay(backoffSeconds[retryCount - 1] * 1000L)
                needsOffsetProbe = sessionUri != null
                return
            }
            DriveLog.retry(op, errorClass, "failed", offset, totalSize)
            throw DriveApiException("upload_failed", "上传失败，请重试")
        }

        // Declared after `persist`: Kotlin local functions cannot be referenced
        // before their declaration point.
        suspend fun discardTrashedSession(): Boolean {
            if (discardedTrashedSession) return false
            discardedTrashedSession = true
            DriveLog.retry("verify", "trashed_result", "discard_session", 0L, totalSize)
            sessionUri = null
            offset = 0L
            needsOffsetProbe = false
            persist(DriveUploadState.RUNNING, null, 0L)
            return true
        }

        persist(DriveUploadState.RUNNING)
        onStateChanged?.invoke(DriveUploadState.RUNNING, offset, totalSize)

        try {
            var recreatedOnExpiry = false
            while (true) {
                // Snapshot into a val: `sessionUri` is mutated by
                // discardTrashedSession, so it can no longer be smart-cast.
                val probeUri = sessionUri
                if (probeUri != null && needsOffsetProbe) {
                    val probe = try {
                        queryUploadOffset(probeUri, totalSize, tokenProvider)
                    } catch (e: IOException) {
                        handleTransientFailure("offset_probe", e.javaClass.simpleName)
                        continue
                    } catch (e: DriveApiException) {
                        if (e.statusCode != null && e.statusCode in 500..599) {
                            handleTransientFailure("offset_probe", "Http${e.statusCode}")
                            continue
                        }
                        throw e
                    }

                    needsOffsetProbe = false
                    when (probe) {
                        is OffsetProbeResult.Completed -> {
                            onVerifying?.invoke()
                            val localMd5 = finalizeLocalMd5()
                            val result = try {
                                verifyAndBuildResult(
                                    json = probe.json,
                                    localMd5 = localMd5,
                                    totalSize = totalSize,
                                    assetId = assetId ?: mergedProps["assetId"],
                                    allowDeleteOnMismatch = existingFileId == null,
                                    tokenProvider = tokenProvider,
                                )
                            } catch (e: DriveApiException) {
                                if (e.code == "trashed_result" && discardTrashedSession()) continue
                                throw e
                            }
                            persist(DriveUploadState.COMPLETED, sessionUri, totalSize, result.driveFileId, null)
                            onProgress?.invoke(totalSize, totalSize, totalChunks, totalChunks)
                            return result
                        }
                        is OffsetProbeResult.ResumeAt -> {
                            offset = probe.offset.coerceIn(0L, totalSize)
                            catchUpMd5IfNeeded(offset)
                            val chunkIdx = ((offset / effectiveChunkSize).toInt()).coerceIn(0, totalChunks)
                            onProgress?.invoke(offset, totalSize, chunkIdx, totalChunks)
                        }
                        OffsetProbeResult.SessionExpired -> {
                            sessionUri = null
                            offset = 0L
                        }
                    }
                }

                if (sessionUri == null) {
                    val createdUri = try {
                        createResumableSession(
                            fileName = fileName,
                            mimeType = mimeType,
                            folderId = targetFolderId,
                            appProperties = mergedProps,
                            totalSize = totalSize,
                            existingFileId = existingFileId,
                            tokenProvider = tokenProvider,
                        )
                    } catch (e: IOException) {
                        handleTransientFailure("session_init", e.javaClass.simpleName)
                        continue
                    } catch (e: DriveApiException) {
                        if (e.statusCode == 404 && folderRecovery != null && !folderRecoveredOnce && existingFileId == null) {
                            folderRecoveredOnce = true
                            targetFolderId = folderRecovery.invoke()
                            continue
                        }
                        if (e.statusCode != null && e.statusCode in 500..599) {
                            handleTransientFailure("session_init", "Http${e.statusCode}")
                            continue
                        }
                        throw e
                    }
                    sessionUri = createdUri
                    offset = 0L
                    needsOffsetProbe = false
                    onSessionCreated?.invoke(createdUri)
                    persist(DriveUploadState.RUNNING, createdUri, 0L)
                }

                if (totalSize == 0L) {
                    // Snapshot: `sessionUri` is mutated by discardTrashedSession,
                    // so the compiler cannot smart-cast it to non-null here.
                    val emptySessionUri = sessionUri
                        ?: throw DriveApiException("no_session", "Resumable session missing before empty upload")
                    val completedJson = try {
                        uploadEmptyFile(emptySessionUri, tokenProvider)
                    } catch (e: IOException) {
                        handleTransientFailure("chunk_empty", e.javaClass.simpleName)
                        continue
                    } catch (e: DriveApiException) {
                        if (e.statusCode != null && e.statusCode in 500..599) {
                            handleTransientFailure("chunk_empty", "Http${e.statusCode}")
                            continue
                        }
                        throw e
                    }
                    onVerifying?.invoke()
                    val localMd5 = finalizeLocalMd5()
                    val result = try {
                        verifyAndBuildResult(
                            json = completedJson,
                            localMd5 = localMd5,
                            totalSize = 0L,
                            assetId = assetId ?: mergedProps["assetId"],
                            allowDeleteOnMismatch = existingFileId == null,
                            tokenProvider = tokenProvider,
                        )
                    } catch (e: DriveApiException) {
                        if (e.code == "trashed_result" && discardTrashedSession()) continue
                        throw e
                    }
                    persist(DriveUploadState.COMPLETED, sessionUri, 0L, result.driveFileId, null)
                    onProgress?.invoke(0L, 0L, 1, 1)
                    return result
                }

                if (offset >= totalSize) {
                    throw DriveApiException("unexpected_eof", "Reached end of file without completion response")
                }

                val remaining = totalSize - offset
                val chunkLen = minOf(effectiveChunkSize, remaining)
                val chunkEnd = offset + chunkLen - 1L
                val currentSessionUri = sessionUri!!
                val currentChunkIndex = ((offset / effectiveChunkSize).toInt() + 1).coerceIn(1, totalChunks)

                val chunkResult = try {
                    uploadChunkFromSource(
                        sessionUri = currentSessionUri,
                        source = source,
                        offset = offset,
                        chunkLen = chunkLen,
                        totalSize = totalSize,
                        mimeType = mimeType,
                        tokenProvider = tokenProvider,
                        onBytesStreamed = { streamOffset, data, len ->
                            val endByte = streamOffset + len
                            if (endByte > md5DigestedBytes) {
                                val skip = (md5DigestedBytes - streamOffset).coerceAtLeast(0L).toInt()
                                if (skip < len) {
                                    md5Digest.update(data, skip, len - skip)
                                    md5DigestedBytes = endByte
                                }
                            }
                        },
                    )
                } catch (e: IOException) {
                    handleTransientFailure("chunk_put", e.javaClass.simpleName)
                    continue
                } catch (e: DriveApiException) {
                    if (e.statusCode != null && e.statusCode in 500..599) {
                        handleTransientFailure("chunk_put", "Http${e.statusCode}")
                        continue
                    }
                    throw e
                }

                when (chunkResult) {
                    is ChunkUploadResult.Incomplete -> {
                        retryCount = 0
                        offset = if (chunkResult.nextOffset > offset) {
                            chunkResult.nextOffset
                        } else {
                            chunkEnd + 1L
                        }
                        persist(DriveUploadState.RUNNING, currentSessionUri, offset)
                        onProgress?.invoke(offset, totalSize, currentChunkIndex, totalChunks)
                        if (chunkDelayMs > 0L && offset < totalSize) {
                            delay(chunkDelayMs)
                        }
                    }
                    is ChunkUploadResult.Completed -> {
                        onVerifying?.invoke()
                        val localMd5 = finalizeLocalMd5()
                        val result = try {
                            verifyAndBuildResult(
                                json = chunkResult.json,
                                localMd5 = localMd5,
                                totalSize = totalSize,
                                assetId = assetId ?: mergedProps["assetId"],
                                allowDeleteOnMismatch = existingFileId == null,
                                tokenProvider = tokenProvider,
                            )
                        } catch (e: DriveApiException) {
                            if (e.code == "trashed_result" && discardTrashedSession()) continue
                            throw e
                        }
                        persist(DriveUploadState.COMPLETED, currentSessionUri, totalSize, result.driveFileId, null)
                        onProgress?.invoke(totalSize, totalSize, totalChunks, totalChunks)
                        return result
                    }
                    ChunkUploadResult.SessionExpired -> {
                        if (recreatedOnExpiry) {
                            throw DriveApiException("session_expired", "上传会话已过期，请重试", 410)
                        }
                        recreatedOnExpiry = true
                        sessionUri = null
                        offset = 0L
                        needsOffsetProbe = false
                        persist(DriveUploadState.RUNNING, null, 0L)
                    }
                }
            }
        } catch (e: DriveApiException) {
            val state = if (e.code == "needs_auth") DriveUploadState.NEEDS_AUTH else DriveUploadState.FAILED
            persist(state, sessionUri, offset, null, e.code)
            throw e
        } catch (t: Throwable) {
            persist(DriveUploadState.FAILED, sessionUri, offset, null, t.javaClass.simpleName)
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
        appProperties: Map<String, String>,
        totalSize: Long,
        existingFileId: String? = null,
        tokenProvider: DriveTokenProvider,
    ): String {
        val urlBuilder = uploadBaseUrl.newBuilder()
            .addPathSegments("drive/v3/files")
        if (!existingFileId.isNullOrBlank()) {
            urlBuilder.addPathSegment(existingFileId)
        }
        val url = urlBuilder
            .addQueryParameter("uploadType", "resumable")
            .addQueryParameter("fields", "id,name,md5Checksum,size,trashed")
            .build()

        val metadata = JSONObject().apply {
            put("name", fileName)
            if (existingFileId.isNullOrBlank()) {
                put("parents", JSONArray().put(folderId))
            }
            if (appProperties.isNotEmpty()) {
                val propsJson = JSONObject()
                appProperties.forEach { (k, v) -> propsJson.put(k, v) }
                put("appProperties", propsJson)
            }
        }.toString()

        executeWithAuthRetry("session_init", tokenProvider) { token ->
            val builder = Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $token")
                .header("X-Upload-Content-Type", mimeType)
                .header("X-Upload-Content-Length", totalSize.toString())
            if (!existingFileId.isNullOrBlank()) {
                builder.patch(metadata.toRequestBody(JSON_MEDIA_TYPE))
            } else {
                builder.post(metadata.toRequestBody(JSON_MEDIA_TYPE))
            }
            builder.build()
        }.use { resp ->
            if (!resp.isSuccessful) {
                if (resp.code == 403 && resp.body.string().contains("storageQuotaExceeded")) {
                    throw DriveApiException("storage_quota_exceeded", "Google Drive 空间不足", 403)
                }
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

    private suspend fun uploadChunkFromSource(
        sessionUri: String,
        source: DriveUploadSource,
        offset: Long,
        chunkLen: Long,
        totalSize: Long,
        mimeType: String,
        tokenProvider: DriveTokenProvider,
        onBytesStreamed: (streamOffset: Long, data: ByteArray, len: Int) -> Unit,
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
                    source.openInputStream(offset).use { input ->
                        var pos = offset
                        var left = chunkLen
                        while (left > 0) {
                            val toRead = minOf(buf.size.toLong(), left).toInt()
                            val n = input.read(buf, 0, toRead)
                            if (n <= 0) break
                            sink.write(buf, 0, n)
                            onBytesStreamed(pos, buf, n)
                            pos += n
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
                403 -> {
                    if (resp.body.string().contains("storageQuotaExceeded")) {
                        throw DriveApiException("storage_quota_exceeded", "Google Drive 空间不足", 403)
                    }
                    throw DriveApiException("chunk_put_failed", "HTTP 403", 403)
                }
                else -> throw DriveApiException("chunk_put_failed", "HTTP ${resp.code}", resp.code)
            }
        }
    }

    private suspend fun verifyAndBuildResult(
        json: JSONObject,
        localMd5: String,
        totalSize: Long,
        assetId: String?,
        allowDeleteOnMismatch: Boolean = true,
        tokenProvider: DriveTokenProvider,
    ): DriveUploadResult {
        val driveFileId = json.optString("id")
        val remoteMd5 = json.optString("md5Checksum")
        if (driveFileId.isBlank()) {
            throw DriveApiException("missing_file_id", "服务端未返回文件 ID")
        }
        // build 111: a completed session that resolves to a trashed file (the
        // file was moved to trash after the original upload finished) must not
        // count as success even when the md5 matches. The caller discards the
        // session and re-uploads into a fresh file.
        if (json.optBoolean("trashed", false)) {
            if (!assetId.isNullOrBlank()) {
                DriveLog.verify(assetId, false, totalSize)
            }
            throw DriveApiException("trashed_result", "云端文件已在回收站")
        }
        val match = remoteMd5.isNotBlank() && remoteMd5.equals(localMd5, ignoreCase = true)
        if (!assetId.isNullOrBlank()) {
            DriveLog.verify(assetId, match, totalSize)
        }
        if (!match) {
            if (allowDeleteOnMismatch) {
                try {
                    deleteFile(driveFileId, tokenProvider)
                } catch (_: Throwable) {
                }
            }
            throw DriveApiException(
                "md5_mismatch",
                "文件校验不一致，请重试",
            )
        }
        return DriveUploadResult(
            driveFileId = driveFileId,
            md5Checksum = remoteMd5,
            uploadedBytes = totalSize,
        )
    }

    private fun isRateLimitResponse(resp: Response): Boolean {
        if (resp.code == 429) return true
        if (resp.code != 403) return false
        val preview = try {
            resp.peekBody(4096).string()
        } catch (_: Throwable) {
            ""
        }
        return preview.contains("rateLimitExceeded", ignoreCase = true) ||
            preview.contains("userRateLimitExceeded", ignoreCase = true)
    }

    private suspend fun executeWithAuthRetry(
        op: String,
        tokenProvider: DriveTokenProvider,
        bytes: Long = 0L,
        requestBuilder: (token: String) -> Request,
    ): Response {
        var token = tokenProvider.getAccessToken()
        var authAttempt = 0
        var rateAttempt = 0
        while (true) {
            val req = requestBuilder(token)
            val startMs = System.currentTimeMillis()
            val resp = kotlinx.coroutines.suspendCancellableCoroutine<Response> { continuation ->
                val call = client.newCall(req)
                continuation.invokeOnCancellation { call.cancel() }
                call.enqueue(object : okhttp3.Callback {
                    override fun onFailure(call: okhttp3.Call, e: java.io.IOException) {
                        continuation.resumeWith(Result.failure(e))
                    }

                    override fun onResponse(call: okhttp3.Call, response: Response) {
                        continuation.resume(response) { _, undelivered, _ -> undelivered.close() }
                    }
                })
            }
            val elapsedMs = System.currentTimeMillis() - startMs
            // One request per file would push everything else out of the log.
            if (op != OP_REVISIONS || !resp.isSuccessful) {
                DriveLog.http(op, DriveLog.hostOf(req.url), resp.code, bytes, elapsedMs)
            }

            if (resp.code == 401 && authAttempt == 0) {
                resp.close()
                authAttempt++
                token = tokenProvider.refreshAccessToken(token)
                continue
            }
            if (resp.code == 401) {
                resp.close()
                throw DriveApiException("needs_auth", "授权已过期，请重新授权", 401)
            }
            if (rateAttempt < rateLimitBackoffMs.size && isRateLimitResponse(resp)) {
                val retryAfterMs = resp.header("Retry-After")
                    ?.trim()
                    ?.toLongOrNull()
                    ?.let { it.coerceAtLeast(1L) * 1000L }
                val waitMs = maxOf(rateLimitBackoffMs[rateAttempt], retryAfterMs ?: 0L)
                    .coerceAtMost(60_000L)
                DriveLog.w(
                    "[DRIVE] rate_limit op=$op status=${resp.code} attempt=${rateAttempt + 1} wait_ms=$waitMs",
                )
                resp.close()
                rateAttempt++
                delayFn(waitMs)
                continue
            }
            return resp
        }
    }
}
