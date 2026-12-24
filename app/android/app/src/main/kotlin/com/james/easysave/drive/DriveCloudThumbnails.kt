package com.james.easysave.drive

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import com.james.easysave.MediaStoreBridge
import com.james.easysave.PresentMediaInfo
import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.io.File
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.roundToInt

internal class DriveCloudThumbnails(
    private val context: Context,
    private val store: DriveUploadStore,
    private val api: DriveApiClient,
    private val tokens: DriveTokenProvider,
    private val network: NetworkCapabilityChecker,
    private val account: () -> String?,
    private val wifiOnly: () -> Boolean,
    private val resolveLocal: (String) -> PresentMediaInfo? =
        { MediaStoreBridge.resolvePresentMedia(context, it) },
    private val freedThumbs: FreedThumbStore? = null,
) {
    private val state = context.getSharedPreferences("drive_cloud_thumbnails", Context.MODE_PRIVATE)
    private val cache = CloudThumbCache(File(context.cacheDir, "cloud_thumbs"))
    private val backfillLock = Mutex()
    private val loadSampleCounter = AtomicLong(0L)

    /** Files no thumbnail can be made of. Nothing waits for them. */
    private val unencodable = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    fun uploadedThumbId(job: DriveUploadJob): String? {
        val accountId = account() ?: return null
        val mediaId = job.driveFileId ?: return null
        val binding = key(accountId, job.assetId, mediaId)
        return (state.getString(binding, null) ?: catalogThumbId(job.assetId, mediaId))
            ?.takeIf { it != rejectedId(binding) }
    }

    /** The Drive file of [job] when it still needs a thumbnail. The local file may be gone. */
    private fun withoutThumb(job: DriveUploadJob, accountId: String): String? {
        if (job.kind != DriveUploadJob.KIND_MEDIA || job.state != DriveJobState.DONE ||
            job.role == "xmp" || job.mediaId.isBlank() || job.platform !in DriveUploadScheduler.ALLOWED_PLATFORMS
        ) return null
        val mediaId = job.driveFileId ?: return null
        val binding = key(accountId, job.assetId, mediaId)
        val catalogId = catalogThumbId(job.assetId, mediaId)
        if (state.contains(binding) || (catalogId != null && catalogId != rejectedId(binding))) return null
        return mediaId
    }

    /** Whether [backfillOne] still has a thumbnail to upload for one of [jobs]. */
    fun pending(jobs: Collection<DriveUploadJob>): Boolean {
        val accountId = account() ?: return false
        return jobs.any {
            it.assetId !in unencodable && withoutThumb(it, accountId) != null && resolveLocal(it.mediaId) != null
        }
    }

    /** Uploads one missing thumbnail, of a [preferred] file if there is one. */
    suspend fun backfillOne(
        preferred: (DriveUploadJob) -> Boolean = { false },
        onUploaded: (DriveUploadJob) -> Unit,
    ): Boolean = backfillLock.withLock {
        val accountId = account() ?: return@withLock false
        if (!networkAllowed()) return@withLock false
        for (job in store.getAllJobs().sortedBy { if (preferred(it)) 0 else 1 }) {
            val mediaId = withoutThumb(job, accountId) ?: continue
            val binding = key(accountId, job.assetId, mediaId)
            val local = resolveLocal(job.mediaId) ?: continue
            if (account() != accountId || !networkAllowed()) break
            val tmp = File.createTempFile("drive-thumb-", ".jpg", context.cacheDir)
            try {
                val existing = api.findByAssetId(job.assetId, tokens, kind = "thumb")
                val thumbId = if (existing != null && rejectedId(binding) != existing.id) {
                    existing.id
                } else {
                    if (!encode(local.uri, local.mimeType, tmp)) {
                        unencodable.add(job.assetId)
                        continue
                    }
                    val folder = api.ensureThumbFolderPath(job.platform, tokens, store)
                    api.uploadFileResumable(
                        uploadId = "thumb:${job.assetId}",
                        file = tmp,
                        fileName = "${job.fileName.substringBeforeLast('.')}_${DriveLog.shortHash(job.assetId)}.jpg",
                        mimeType = "image/jpeg",
                        folderId = folder,
                        assetId = job.assetId,
                        tokenProvider = tokens,
                        appProperties = mapOf("kind" to "thumb", "assetId" to job.assetId, "schema" to "1"),
                        networkChecker = network,
                    ).driveFileId
                }
                if (account() == accountId) {
                    state.edit().putString(binding, thumbId).remove("missing:$binding").commit()
                    onUploaded(job)
                }
                return@withLock true
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Retry on a subsequent low-priority pass.
                return@withLock false
            } finally {
                tmp.delete()
            }
        }
        false
    }

    suspend fun load(assetId: String, mediaId: String): ByteArray? =
        loadWithSource(assetId, mediaId).first

    suspend fun loadWithSource(assetId: String, mediaId: String): Pair<ByteArray?, String> {
        val started = System.currentTimeMillis()
        freedThumbs?.read(assetId)?.let { localFreed ->
            logFreeThumbLoad("freed")
            DriveLog.d("[DRIVE] cloud_thumb asset=${DriveLog.shortHash(assetId)} source=freed ms=${System.currentTimeMillis() - started}")
            return localFreed to "freed"
        }
        val accountId = account()
        if (accountId == null || mediaId.isBlank()) {
            logFreeThumbLoad("placeholder")
            return null to "placeholder"
        }
        val binding = key(accountId, assetId, mediaId)
        val (bytes, source) = cache.load(
            key = binding,
            networkAllowed = { account() == accountId && networkAllowed() },
            thumbFile = {
                val id = state.getString(binding, null) ?: catalogThumbId(assetId, mediaId)
                if (id.isNullOrBlank() || id == rejectedId(binding)) null
                else try {
                    api.downloadThumbFile(id, tokens)
                } catch (e: DriveApiException) {
                    if (e.statusCode == 404 || e.statusCode == 410) {
                        state.edit().remove(binding).putString("missing:$binding", id).apply()
                    }
                    null
                } catch (e: java.io.IOException) {
                    null
                }
            },
            thumbnailLink = {
                try {
                    api.downloadDriveThumbnailLink(mediaId, tokens)
                } catch (_: DriveApiException) {
                    null
                } catch (_: java.io.IOException) {
                    null
                }
            },
        )
        val freeSource = when (source) {
            "cache" -> "cloud_cache"
            "thumb_file", "thumbnail_link" -> "network"
            else -> "placeholder"
        }
        logFreeThumbLoad(freeSource)
        DriveLog.d("[DRIVE] cloud_thumb asset=${DriveLog.shortHash(assetId)} source=$source ms=${System.currentTimeMillis() - started}")
        return bytes.takeIf { account() == accountId } to freeSource
    }

    private fun logFreeThumbLoad(source: String) {
        val n = loadSampleCounter.incrementAndGet()
        if (n == 1L || n % 20L == 0L) {
            DriveLog.d("[FREE] thumb_load source=$source")
        }
    }

    private fun catalogThumbId(assetId: String, mediaId: String): String? {
        val postKey = assetId.substringBeforeLast('#')
        val post = store.getPostCacheByKey(postKey) ?: return null
        val files = runCatching { JSONObject(post.jsonContent).optJSONArray("files") }.getOrNull()
            ?: return null
        for (index in 0 until files.length()) {
            val file = files.optJSONObject(index) ?: continue
            if (file.optString("assetId") == assetId && file.optString("driveFileId") == mediaId) {
                return file.optString("thumbDriveFileId").takeIf { it.isNotBlank() }
            }
        }
        return null
    }

    private fun rejectedId(binding: String): String? = state.getString("missing:$binding", null)
    private fun key(accountId: String, assetId: String, mediaId: String) = "$accountId/$assetId/$mediaId"
    private fun networkAllowed() = network.isDefaultNetworkValidated() &&
        (!wifiOnly() || network.isDefaultNetworkUnmetered())

    private fun encode(uri: Uri, mime: String, out: File): Boolean =
        encodeMediaThumb(context, uri, mime, out)

    companion object {
        internal fun encodeMediaThumb(context: Context, uri: Uri, mime: String, out: File): Boolean {
            val source = when {
                mime.startsWith("video/") -> videoFrame(context, uri)
                Build.VERSION.SDK_INT >= 28 -> ImageDecoder.decodeBitmap(
                    ImageDecoder.createSource(context.contentResolver, uri),
                ) { decoder, info, _ ->
                    val (w, h) = dimensions(info.size.width, info.size.height)
                    decoder.setTargetSize(w, h)
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                }
                else -> context.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it) }
            } ?: return false
            return try {
                writeJpeg(source, out)
            } finally {
                source.recycle()
            }
        }

        private fun videoFrame(context: Context, uri: Uri): Bitmap? {
            val retriever = MediaMetadataRetriever()
            return try {
                retriever.setDataSource(context, uri)
                val width = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
                val height = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
                if (Build.VERSION.SDK_INT >= 27 && width > 0 && height > 0) {
                    val (w, h) = dimensions(width, height)
                    retriever.getScaledFrameAtTime(-1, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, w, h)
                } else {
                    retriever.getFrameAtTime(-1, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                }
            } finally {
                retriever.release()
            }
        }

        internal fun writeJpeg(source: Bitmap, output: File): Boolean {
            val (width, height) = dimensions(source.width, source.height)
            val scaled = Bitmap.createScaledBitmap(source, width, height, true)
            return try {
                output.outputStream().use { scaled.compress(Bitmap.CompressFormat.JPEG, 78, it) }
            } finally {
                if (scaled !== source) scaled.recycle()
            }
        }

        internal fun dimensions(width: Int, height: Int): Pair<Int, Int> {
            val scale = 420.0 / maxOf(width, height)
            return (width * scale).roundToInt().coerceAtLeast(1) to
                (height * scale).roundToInt().coerceAtLeast(1)
        }
    }
}
