package com.james.easysave.drive

import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import okhttp3.Call
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request

data class DriveViewLoadResult(
    val status: String, // ok | waiting_wifi | md5_mismatch | failed | cancelled
    val source: String? = null, // cache | network
    val path: String? = null,
    val bytes: Long = 0L,
    val expectedBytes: Long = 0L,
)

/**
 * LRU disk cache (`cacheDir/drive_view`, default 300 MB) for viewing
 * `cloudOnly` Drive images at original resolution without saving to the album.
 *
 * Every network download is streamed into a temporary file, verified against
 * Drive `md5Checksum` (when available), and atomically promoted to `<fileId>.orig`.
 * On `下载到本机`, [getVerifiedFileIfPresent] lets `DriveRestoreQueue` reuse the
 * already-verified file via `localSourcePath` without re-downloading.
 */
internal class DriveViewCache(
    private val directory: File,
    private val maxBytes: Long = DEFAULT_MAX_BYTES,
    private val client: OkHttpClient = DriveApiClient.defaultClient(),
    private val apiBaseUrl: HttpUrl = "https://www.googleapis.com".toHttpUrl(),
    private val nowMs: () -> Long = { System.currentTimeMillis() },
) {
    companion object {
        const val DEFAULT_MAX_BYTES: Long = 300L * 1024L * 1024L
        private const val SUFFIX_ORIG = ".orig"
        private const val TEMP_MAX_AGE_MS = 60L * 60L * 1000L

        fun sanitizeKey(driveFileId: String): String =
            driveFileId.trim().replace(Regex("[^A-Za-z0-9._-]"), "_")
    }

    private val inFlightJobs = ConcurrentHashMap<String, Job>()
    private val inFlightCalls = ConcurrentHashMap<String, Call>()

    fun fileFor(driveFileId: String): File =
        File(directory, "${sanitizeKey(driveFileId)}$SUFFIX_ORIG")

    /**
     * Returns the cached original file if it exists, is non-empty, and matches
     * [expectedSize] and [expectedMd5] (when provided). Updates `lastModified`
     * for LRU tracking.
     */
    fun getVerifiedFileIfPresent(
        driveFileId: String,
        expectedSize: Long? = null,
        expectedMd5: String? = null,
    ): File? {
        if (driveFileId.isBlank()) return null
        val file = fileFor(driveFileId)
        if (!file.exists() || !file.isFile) return null
        val len = file.length()
        if (len <= 0L) {
            runCatching { file.delete() }
            return null
        }
        if (expectedSize != null && expectedSize > 0L && len != expectedSize) {
            runCatching { file.delete() }
            return null
        }
        val expectedHash = expectedMd5?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (expectedHash != null) {
            val actualHash = runCatching { DriveApiClient.computeFileMd5(file).lowercase() }
                .getOrNull()
            if (actualHash == null || actualHash != expectedHash) {
                runCatching { file.delete() }
                return null
            }
        }
        runCatching { file.setLastModified(nowMs()) }
        return file
    }

    fun cancel(driveFileId: String) {
        val key = sanitizeKey(driveFileId)
        inFlightCalls.remove(key)?.cancel()
        inFlightJobs.remove(key)?.cancel()
    }

    suspend fun loadOriginal(
        assetId: String,
        driveFileId: String,
        tokenProvider: DriveTokenProvider,
        allowMobile: Boolean,
        isWifiOnly: () -> Boolean,
        isUnmeteredNetwork: () -> Boolean,
        expectedSizeHint: Long? = null,
        expectedMd5Hint: String? = null,
    ): DriveViewLoadResult {
        val started = nowMs()
        val shortAsset = DriveLog.shortHash(assetId.ifBlank { driveFileId })
        val key = sanitizeKey(driveFileId)
        if (driveFileId.isBlank()) {
            return DriveViewLoadResult(status = "failed")
        }

        val cached = getVerifiedFileIfPresent(
            driveFileId = driveFileId,
            expectedSize = expectedSizeHint,
            expectedMd5 = expectedMd5Hint,
        )
        if (cached != null) {
            val bytes = cached.length()
            val ms = (nowMs() - started).coerceAtLeast(0L)
            DriveLog.d(
                "[FREE] view_original asset=$shortAsset source=cache bytes=$bytes ms=$ms result=ok",
            )
            return DriveViewLoadResult(
                status = "ok",
                source = "cache",
                path = cached.absolutePath,
                bytes = bytes,
                expectedBytes = bytes,
            )
        }

        if (!allowMobile && isWifiOnly() && !isUnmeteredNetwork()) {
            return DriveViewLoadResult(
                status = "waiting_wifi",
                expectedBytes = expectedSizeHint ?: 0L,
            )
        }

        if (!directory.exists()) directory.mkdirs()

        val api = DriveApiClient(client = client, apiBaseUrl = apiBaseUrl)
        var expectedMd5 = expectedMd5Hint?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        var expectedSize = expectedSizeHint?.takeIf { it > 0L }
        if (expectedMd5 == null) {
            val meta = api.getFileMetadata(driveFileId, tokenProvider)
            if (meta.status != "ok") {
                val ms = (nowMs() - started).coerceAtLeast(0L)
                DriveLog.d(
                    "[FREE] view_original asset=$shortAsset source=network bytes=0 ms=$ms result=failed",
                )
                return DriveViewLoadResult(status = "failed")
            }
            expectedMd5 = meta.md5Checksum?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
            if (expectedSize == null) expectedSize = meta.size?.takeIf { it > 0L }
        }

        val currentJob = currentCoroutineContext()[Job]
        if (currentJob != null) {
            inFlightJobs[key] = currentJob
        }

        val tempFile = File(directory, "$key.tmp.${UUID.randomUUID()}")
        var downloadedBytes = 0L
        try {
            var token = tokenProvider.getAccessToken()
            var retriedAuth = false
            while (true) {
                currentCoroutineContext().ensureActive()
                val url = apiBaseUrl.newBuilder()
                    .addPathSegments("drive/v3/files/$driveFileId")
                    .addQueryParameter("alt", "media")
                    .build()
                val req = Request.Builder()
                    .url(url)
                    .header("Authorization", "Bearer $token")
                    .get()
                    .build()
                val call = client.newCall(req)
                inFlightCalls[key] = call
                val response = try {
                    call.execute()
                } catch (e: IOException) {
                    if (call.isCanceled()) {
                        throw CancellationException("Drive view download cancelled")
                    }
                    throw e
                } finally {
                    inFlightCalls.remove(key, call)
                }

                response.use { resp ->
                    if (resp.code == 401 && !retriedAuth) {
                        retriedAuth = true
                        token = tokenProvider.refreshAccessToken(token)
                        return@use
                    }
                    if (!resp.isSuccessful) {
                        val ms = (nowMs() - started).coerceAtLeast(0L)
                        DriveLog.d(
                            "[FREE] view_original asset=$shortAsset source=network bytes=0 ms=$ms result=failed",
                        )
                        return DriveViewLoadResult(status = "failed")
                    }
                    val body = resp.body ?: run {
                        val ms = (nowMs() - started).coerceAtLeast(0L)
                        DriveLog.d(
                            "[FREE] view_original asset=$shortAsset source=network bytes=0 ms=$ms result=failed",
                        )
                        return DriveViewLoadResult(status = "failed")
                    }
                    val digest = MessageDigest.getInstance("MD5")
                    downloadedBytes = 0L
                    val buf = ByteArray(64 * 1024)
                    body.byteStream().use { inp ->
                        tempFile.outputStream().use { out ->
                            while (true) {
                                currentCoroutineContext().ensureActive()
                                val n = inp.read(buf)
                                if (n <= 0) break
                                out.write(buf, 0, n)
                                digest.update(buf, 0, n)
                                downloadedBytes += n
                            }
                        }
                    }
                    val actualMd5 = digest.digest().joinToString("") { "%02x".format(it) }
                    if (expectedMd5 != null && !actualMd5.equals(expectedMd5, ignoreCase = true)) {
                        runCatching { tempFile.delete() }
                        val ms = (nowMs() - started).coerceAtLeast(0L)
                        DriveLog.d(
                            "[FREE] view_original asset=$shortAsset source=network bytes=$downloadedBytes ms=$ms result=md5_mismatch",
                        )
                        return DriveViewLoadResult(
                            status = "md5_mismatch",
                            bytes = downloadedBytes,
                        )
                    }
                    val target = fileFor(driveFileId)
                    if (target.exists()) runCatching { target.delete() }
                    if (!tempFile.renameTo(target)) {
                        tempFile.copyTo(target, overwrite = true)
                        runCatching { tempFile.delete() }
                    }
                    runCatching { target.setLastModified(nowMs()) }
                    evictToLimit()
                    val ms = (nowMs() - started).coerceAtLeast(0L)
                    DriveLog.d(
                        "[FREE] view_original asset=$shortAsset source=network bytes=$downloadedBytes ms=$ms result=ok",
                    )
                    return DriveViewLoadResult(
                        status = "ok",
                        source = "network",
                        path = target.absolutePath,
                        bytes = downloadedBytes,
                        expectedBytes = downloadedBytes,
                    )
                }
            }
        } catch (c: CancellationException) {
            runCatching { tempFile.delete() }
            val ms = (nowMs() - started).coerceAtLeast(0L)
            DriveLog.d(
                "[FREE] view_original asset=$shortAsset source=network bytes=$downloadedBytes ms=$ms result=cancelled",
            )
            throw c
        } catch (_: Throwable) {
            runCatching { tempFile.delete() }
            val ms = (nowMs() - started).coerceAtLeast(0L)
            DriveLog.d(
                "[FREE] view_original asset=$shortAsset source=network bytes=$downloadedBytes ms=$ms result=failed",
            )
            return DriveViewLoadResult(status = "failed")
        } finally {
            if (currentJob != null) {
                inFlightJobs.remove(key, currentJob)
            }
        }
    }

    fun evictToLimit() {
        val children = directory.listFiles() ?: return
        val cutoff = nowMs() - TEMP_MAX_AGE_MS
        val originals = mutableListOf<File>()
        var total = 0L
        for (f in children) {
            if (!f.isFile) continue
            if (f.name.contains(".tmp.")) {
                if (f.lastModified() < cutoff) {
                    runCatching { f.delete() }
                }
                continue
            }
            if (f.name.endsWith(SUFFIX_ORIG)) {
                originals.add(f)
                total += f.length()
            }
        }
        if (total <= maxBytes) return
        originals.sortBy { it.lastModified() }
        for (f in originals) {
            if (total <= maxBytes) break
            val len = f.length()
            if (runCatching { f.delete() }.getOrDefault(false)) {
                total -= len
            }
        }
    }
}
