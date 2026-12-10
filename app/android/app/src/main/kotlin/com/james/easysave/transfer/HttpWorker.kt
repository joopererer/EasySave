package com.james.easysave.transfer

import com.james.easysave.drive.DriveAuthManager
import com.james.easysave.drive.DriveLog
import com.james.easysave.drive.DriveTokenProvider
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

import android.content.Context
import com.james.easysave.policy.MediaPolicyRedirects
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.isActive
import okhttp3.Call
import okhttp3.CookieJar
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.URI
import java.nio.channels.FileLock
import java.util.Locale
import java.util.concurrent.TimeUnit
import kotlin.coroutines.coroutineContext

/**
 * 真实下载 Worker（OkHttp 5.5.1 + 续传协议 + 请求策略校验）。
 *
 * 核心规范：
 * 1. OkHttpClient: followRedirects(false), followSslRedirects(false), CookieJar.NO_COOKIES, connectTimeout=8000ms, readTimeout=12000ms;
 * 2. 手动处理跳转（最多 5 跳）。每一跳发包前用 policy 校验目标域名和请求头；不在白名单直接终止 (policy_rejected -> failed);
 * 3. Cookie 只来自 enqueue 时内存传入的参数，只发给 policy 允许的域名；不写入 Store、.meta 和日志；
 * 4. 文件：filesDir/transfers/<jobId>.part 和 <jobId>.meta。写入前用 FileChannel.tryLock 锁 .part；拿不到锁记 lock_busy 并按其他错误退避；
 * 5. 续传协议：起点 = .part 实际长度；206 校验 Content-Range 起点与总大小再追加写；200/起点不符/总大小不符截断到 0 重写，记 restart_detected；
 *    416 且长度=total 进 finishing；403/410 进 interrupted，原因 url_expired，并通过 EventChannel 发出 reresolve_required 事件；
 * 6. 空间：写入前检查剩余空间 >= 剩余字节 + 50MB，不够进 storage_full；写入遇 ENOSPC 也进 storage_full，.part 保留；
 * 7. 暂停/取消/onTimeout：call.cancel() 停止写入，不删 .part（仅用户取消才删）；
 * 8. 进度：每 256KB 或 1 秒上报一次；
 * 9. 收尾：校验长度等于 total（已知时）-> done，文件保留在 transfers/。
 */
class HttpWorker(
    private val context: Context? = null,
    private val client: OkHttpClient = defaultClient(),
    transfersDir: File? = null,
    private val spaceChecker: (File) -> Long = { it.usableSpace },
    private val restoreTokenProvider: ((String) -> DriveTokenProvider?)? = null,
) : TransferWorker {

    val targetDir: File = transfersDir
        ?: File(context?.filesDir ?: File("build/transfers"), "transfers")

    companion object {
        const val CONNECT_TIMEOUT_MS = 8000L
        const val READ_TIMEOUT_MS = 12000L
        const val MAX_REDIRECT_HOPS = 5
        const val BUFFER_SIZE = 8192
        const val PROGRESS_REPORT_BYTES = 256 * 1024L
        const val PROGRESS_REPORT_INTERVAL_MS = 1000L
        const val EXTRA_STORAGE_MARGIN_BYTES = 50 * 1024 * 1024L

        fun isNetworkException(t: Throwable): Boolean {
            var curr: Throwable? = t
            while (curr != null) {
                if (curr is java.net.SocketException ||
                    curr is java.net.ConnectException ||
                    curr is java.net.UnknownHostException ||
                    curr is java.net.SocketTimeoutException ||
                    curr is javax.net.ssl.SSLException) {
                    return true
                }
                val msg = curr.message ?: ""
                if (msg.contains("ECONNABORTED", ignoreCase = true) ||
                    msg.contains("ECONNRESET", ignoreCase = true) ||
                    msg.contains("connection abort", ignoreCase = true) ||
                    msg.contains("Software caused connection abort", ignoreCase = true) ||
                    msg.contains("Connection reset", ignoreCase = true) ||
                    msg.contains("Broken pipe", ignoreCase = true)) {
                    return true
                }
                curr = curr.cause
            }
            return false
        }

        fun defaultClient(): OkHttpClient {
            return OkHttpClient.Builder()
                .followRedirects(false)
                .followSslRedirects(false)
                .cookieJar(CookieJar.NO_COOKIES)
                .connectTimeout(CONNECT_TIMEOUT_MS, TimeUnit.MILLISECONDS)
                .readTimeout(READ_TIMEOUT_MS, TimeUnit.MILLISECONDS)
                .build()
        }

        fun parseContentRange(header: String?): Pair<Long, Long>? {
            if (header == null) return null
            val match = Regex("""bytes\s+(\d+)-(\d+)/(\d+|\*)""").find(header.trim()) ?: return null
            val start = match.groupValues[1].toLongOrNull() ?: return null
            val total = if (match.groupValues[3] == "*") -1L else match.groupValues[3].toLongOrNull() ?: -1L
            return Pair(start, total)
        }
    }

    @Volatile
    private var activeCall: Call? = null

    override suspend fun execute(
        job: TransferJob,
        onProgress: suspend (bytesRead: Long, totalBytes: Long) -> Unit,
    ): WorkerResult {
        if (!targetDir.exists()) {
            targetDir.mkdirs()
        }

        val partFile = File(targetDir, "${job.jobId}.part")
        val metaFile = File(targetDir, "${job.jobId}.meta")

        // 1. 获取任务参数（优先从内存获取，若重启恢复则从 .meta 恢复）
        val memoryParams = TransferParamsRegistry.get(job.jobId)
        val storedMeta = TransferMeta.read(metaFile)

        val restore = storedMeta?.driveRestore?.let {
            runCatching { DriveRestoreSource.fromJson(it) }.getOrNull()
                ?: return WorkerResult.OtherError("invalid_restore_source")
        }
        val driveAuth = if (restore != null) {
            val provider = restoreTokenProvider?.invoke(restore.accountKey) ?: context?.let {
                val auth = DriveAuthManager.getInstance(it)
                if (auth.thumbnailAccountKey() == restore.accountKey && auth.hasDriveScopeCached()) {
                    auth.tokenProvider()
                } else null
            } ?: return WorkerResult.OtherError("needs_auth")
            DriveRestoreAuthorization(provider)
        } else null
        val localSourcePath = (memoryParams?.localSourcePath ?: storedMeta?.localSourcePath)
            ?.takeIf { it.isNotBlank() }
        val targetUrl = restore?.url?.toString() ?: memoryParams?.url ?: storedMeta?.url
        if (localSourcePath == null && targetUrl.isNullOrBlank()) {
            TransferLog.e("job=${TransferLog.shortId(job.jobId)} missing url in params and meta")
            return WorkerResult.OtherError("missing_url")
        }

        val headers = memoryParams?.headers ?: emptyMap()
        val cookie = memoryParams?.cookie
        val allowedCookieDomains = memoryParams?.allowedCookieDomains ?: emptyList()
        val policyHosts = memoryParams?.policyHosts ?: emptyList()
        val mime = memoryParams?.mime ?: storedMeta?.mime
        val policyKey = memoryParams?.policyKey ?: storedMeta?.policyKey

        if (cookie.isNullOrBlank() && storedMeta?.requiresCookie == true) {
            TransferLog.w("job=${TransferLog.shortId(job.jobId)} cookie missing after restart -> url_expired/reresolve")
            return WorkerResult.UrlExpired(401, "cookie_missing_after_restart")
        }

        // 2. 文件加锁（tryLock）
        var raf: RandomAccessFile? = null
        var fileLock: FileLock? = null
        val started = System.currentTimeMillis()
        fun logRestore(result: String, bytes: Long = partFile.length()) {
            if (restore == null) return
            DriveLog.d("[DRIVE] restore_download asset=${DriveLog.shortHash(restore.assetId)} bytes=$bytes ms=${System.currentTimeMillis() - started} result=$result")
        }
        try {
            val hasLocalReuse = localSourcePath != null &&
                File(localSourcePath).let { it.exists() && it.isFile && it.length() > 0L }
            if (restore != null && driveAuth != null && !hasLocalReuse) {
                val rejection = checkRestoreMetadata(restore, driveAuth)
                if (rejection != null) {
                    if (rejection == "cloud_missing") {
                        context?.let { com.james.easysave.drive.DriveUploadChannels.recordRestoreMissing(it, restore) }
                    }
                    logRestore(if (rejection == "cloud_missing") "missing" else "failed")
                    return WorkerResult.OtherError(rejection)
                }
            }
            raf = RandomAccessFile(partFile, "rw")
            val channel = raf.channel
            fileLock = try {
                channel.tryLock()
            } catch (t: Throwable) {
                null
            }

            if (fileLock == null) {
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} lock_busy")
                return WorkerResult.OtherError("lock_busy")
            }

            // 3. 本地缓存复用路径：跳过网络请求，直接复制到 .part 并进入收尾流程
            if (localSourcePath != null) {
                val srcFile = File(localSourcePath)
                if (srcFile.exists() && srcFile.isFile && srcFile.length() > 0L) {
                    val totalBytes = srcFile.length()
                    val usableSpace = spaceChecker(targetDir)
                    val requiredSpace = totalBytes + EXTRA_STORAGE_MARGIN_BYTES
                    if (usableSpace < requiredSpace) {
                        TransferLog.w("job=${TransferLog.shortId(job.jobId)} storage_full(local): usable=$usableSpace required=$requiredSpace")
                        return WorkerResult.StorageFull("storage_full", requiredSpace, usableSpace)
                    }
                    raf.setLength(0L)
                    raf.seek(0L)
                    srcFile.inputStream().use { inp ->
                        val buf = ByteArray(BUFFER_SIZE)
                        var copied = 0L
                        while (true) {
                            val n = inp.read(buf)
                            if (n <= 0) break
                            raf.write(buf, 0, n)
                            copied += n
                        }
                        onProgress(copied, totalBytes)
                    }
                    val updatedMeta = (storedMeta ?: TransferMeta(url = targetUrl ?: "")).copy(
                        total = totalBytes,
                        mime = mime ?: storedMeta?.mime,
                        policyKey = policyKey ?: storedMeta?.policyKey,
                        provenance = memoryParams?.provenance ?: storedMeta?.provenance,
                        localSourcePath = localSourcePath,
                    )
                    TransferMeta.write(metaFile, updatedMeta)
                    TransferLog.i("job=${TransferLog.shortId(job.jobId)} local_cache_reuse completed (size=$totalBytes)")
                    return WorkerResult.Success("local_cache_reuse")
                }
                if (targetUrl.isNullOrBlank()) {
                    return WorkerResult.OtherError("local_source_missing")
                }
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} local_source_missing, falling back to network")
            }

            // 4. 执行下载流程（支持起点判断与续传）
            val result = executeDownload(
                job = job,
                partFile = partFile,
                metaFile = metaFile,
                raf = raf,
                targetUrl = targetUrl!!,
                headers = headers,
                cookie = cookie,
                allowedCookieDomains = allowedCookieDomains,
                policyHosts = policyHosts,
                storedMeta = storedMeta,
                mime = mime,
                policyKey = policyKey,
                provenance = memoryParams?.provenance ?: storedMeta?.provenance,
                driveAuth = driveAuth,
                onProgress = onProgress,
            )
            if (restore != null) {
                fileLock.release()
                fileLock = null
                raf.close()
                raf = null
                val downloadedBytes = partFile.length()
                val checked = if (result is WorkerResult.Success && !restore.matches(partFile)) {
                    partFile.delete()
                    WorkerResult.OtherError("md5_mismatch")
                } else result
                if (checked is WorkerResult.OtherError && checked.error == "cloud_missing") {
                    context?.let { com.james.easysave.drive.DriveUploadChannels.recordRestoreMissing(it, restore) }
                }
                val status = when {
                    checked is WorkerResult.Success -> "ok"
                    checked is WorkerResult.OtherError && checked.error == "md5_mismatch" -> "md5_mismatch"
                    checked is WorkerResult.OtherError && checked.error == "cloud_missing" -> "missing"
                    else -> "failed"
                }
                logRestore(status, downloadedBytes)
                return checked
            }
            return result
        } catch (ce: CancellationException) {
            activeCall?.cancel()
            val stoppedAt = partFile.length()
            TransferLog.i("job=${TransferLog.shortId(job.jobId)} stopped_at=$stoppedAt")
            logRestore("cancelled", stoppedAt)
            throw ce
        } catch (t: Throwable) {
            val msg = if (restore != null) t.javaClass.simpleName else t.message ?: "unknown"
            if (activeCall?.isCanceled() == true) {
                val stoppedAt = partFile.length()
                TransferLog.i("job=${TransferLog.shortId(job.jobId)} stopped_at=$stoppedAt")
                logRestore("cancelled", stoppedAt)
                throw CancellationException("stopped_at=$stoppedAt")
            }
            if (isNetworkException(t)) {
                logRestore("failed")
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} network error: $msg")
                return WorkerResult.NetworkError(msg)
            }
            if (msg.contains("ENOSPC", ignoreCase = true) || msg.contains("No space left", ignoreCase = true)) {
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} storage_full: $msg")
                return WorkerResult.StorageFull("storage_full")
            }
            if (restore != null) {
                logRestore("failed")
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} drive restore failed: $msg")
            } else {
                TransferLog.e("job=${TransferLog.shortId(job.jobId)} execute exception: $msg", t)
            }
            return WorkerResult.OtherError(msg)
        } finally {
            try {
                fileLock?.release()
            } catch (_: Throwable) {}
            try {
                raf?.close()
            } catch (_: Throwable) {}
            activeCall = null
        }
    }

    private suspend fun checkRestoreMetadata(source: DriveRestoreSource, auth: DriveRestoreAuthorization): String? {
        while (true) {
            val request = Request.Builder().url(source.metadataUrl)
            auth.authorize(request, source.metadataUrl)
            val call = client.newCall(request.build())
            activeCall = call
            call.execute().use { response ->
                if (auth.refreshAfterUnauthorized(response)) return@use
                if (response.code == 404 || response.code == 410) return "cloud_missing"
                if (!response.isSuccessful) return "http_${response.code}"
                val metadata = org.json.JSONObject(response.body.string())
                if (metadata.optBoolean("trashed")) return "cloud_missing"
                if (metadata.optString("id") != source.fileId ||
                    !metadata.optString("md5Checksum").equals(source.md5, ignoreCase = true) ||
                    metadata.optLong("size", -1) != source.size) return "restore_metadata_changed"
                return null
            }
        }
    }

    private suspend fun executeDownload(
        job: TransferJob,
        partFile: File,
        metaFile: File,
        raf: RandomAccessFile,
        targetUrl: String,
        headers: Map<String, String>,
        cookie: String?,
        allowedCookieDomains: List<String>,
        policyHosts: List<MediaPolicyRedirects.HostRule>,
        storedMeta: TransferMeta?,
        mime: String?,
        policyKey: String?,
        provenance: Map<String, Any?>? = null,
        driveAuth: DriveRestoreAuthorization? = null,
        onProgress: suspend (bytesRead: Long, totalBytes: Long) -> Unit,
    ): WorkerResult {
        var startOffset = partFile.length()
        val prov = storedMeta?.provenance ?: provenance
        var currentMeta = (storedMeta ?: TransferMeta(url = targetUrl, total = -1L, mime = mime, policyKey = policyKey, provenance = prov)).let {
            if (it.provenance == null && prov != null) it.copy(provenance = prov) else it
        }
        var total = currentMeta.total
        var etag = currentMeta.etag
        var lastModified = currentMeta.lastModified

        var currentUrl = targetUrl
        var currentHop = 0
        var response: Response? = null
        var rateAttempts = 0

        // 重定向与网络请求循环（最多 5 跳）
        while (true) {
            val uri = runCatching { URI(currentUrl) }.getOrNull()
            val host = uri?.host?.lowercase(Locale.ROOT) ?: ""

            // a. Policy 校验 URL 与 Host
            val driveUrl = if (driveAuth != null) {
                currentUrl.toHttpUrlOrNull()?.takeIf { DriveRestoreAuthorization.allows(it) }
                    ?: return WorkerResult.PolicyRejected("policy_rejected")
            } else null
            if (driveAuth == null && policyHosts.isNotEmpty()) {
                val urlRejection = MediaPolicyRedirects.reject(currentUrl, policyHosts)
                if (urlRejection != null) {
                    TransferLog.w("job=${TransferLog.shortId(job.jobId)} policy_rejected code=${urlRejection.code} host=$host")
                    return WorkerResult.PolicyRejected("policy_rejected")
                }
            } else {
                if (uri == null || uri.scheme?.lowercase(Locale.ROOT) != "https" || host.isEmpty() ||
                    uri.rawAuthority?.contains('@') == true || uri.rawUserInfo != null
                ) {
                    TransferLog.w("job=${TransferLog.shortId(job.jobId)} policy_rejected invalid_uri host=$host")
                    return WorkerResult.PolicyRejected("policy_rejected")
                }
            }

            // b. 构建请求头并校验
            val requestHeaders = LinkedHashMap<String, String>()
            if (driveAuth == null) {
                for ((k, v) in headers) {
                    requestHeaders[k] = v
                }
            }
            if (startOffset > 0) {
                requestHeaders["Range"] = "bytes=$startOffset-"
                if (!etag.isNullOrBlank()) {
                    requestHeaders["If-Range"] = etag
                } else if (!lastModified.isNullOrBlank()) {
                    requestHeaders["If-Range"] = lastModified
                }
            }

            val headerRejection = MediaPolicyRedirects.rejectHeaders(requestHeaders, host)
            if (headerRejection != null) {
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} policy_rejected code=${headerRejection.code} host=$host")
                return WorkerResult.PolicyRejected("policy_rejected")
            }

            // c. Cookie 判定：仅当目标域名符合 allowedCookieDomains 时才附加 Cookie
            val attachCookie = if (driveAuth == null && !cookie.isNullOrBlank()) {
                allowedCookieDomains.any { d -> host == d || host.endsWith(".$d") }
            } else {
                false
            }

            val reqBuilder = Request.Builder().url(currentUrl)
            for ((k, v) in requestHeaders) {
                reqBuilder.header(k, v)
            }
            if (attachCookie) {
                reqBuilder.header("Cookie", cookie!!)
            }
            if (driveAuth != null && driveUrl != null) driveAuth.authorize(reqBuilder, driveUrl)

            val req = reqBuilder.build()
            val call = client.newCall(req)
            activeCall = call

            val resp: Response
            try {
                resp = call.execute()
            } catch (e: IOException) {
                if (call.isCanceled() || !coroutineContext.isActive) {
                    val stoppedAt = partFile.length()
                    throw CancellationException("stopped_at=$stoppedAt")
                }
                val reason = if (driveAuth != null) "network_error" else e.message ?: "network_error"
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} network error: $reason")
                return WorkerResult.NetworkError(reason)
            }

            if (driveAuth?.refreshAfterUnauthorized(resp) == true) continue
            if (driveAuth != null && (resp.code == 403 || resp.code == 429) && rateAttempts < 3) {
                val rateLimited = resp.code == 429 || resp.peekBody(4096).string().let {
                    it.contains("rateLimitExceeded", ignoreCase = true)
                }
                if (rateLimited) {
                    val retryAfter = resp.header("Retry-After")?.toLongOrNull()?.coerceIn(0L, 60L) ?: 0L
                    resp.close()
                    kotlinx.coroutines.delay(maxOf(retryAfter, 1L shl rateAttempts++) * 1000)
                    continue
                }
            }
            // d. 处理重定向（3xx）
            if (resp.isRedirect) {
                resp.close()
                if (currentHop >= MAX_REDIRECT_HOPS) {
                    TransferLog.w("job=${TransferLog.shortId(job.jobId)} policy_rejected redirect_limit_exceeded")
                    return WorkerResult.PolicyRejected("policy_rejected")
                }
                val location = resp.header("Location")
                if (location.isNullOrBlank()) {
                    TransferLog.w("job=${TransferLog.shortId(job.jobId)} policy_rejected missing_location")
                    return WorkerResult.PolicyRejected("policy_rejected")
                }
                currentUrl = try {
                    uri!!.resolve(location).toString()
                } catch (t: Throwable) {
                    TransferLog.w("job=${TransferLog.shortId(job.jobId)} policy_rejected invalid_location")
                    return WorkerResult.PolicyRejected("policy_rejected")
                }
                currentHop++
                continue
            }

            response = resp
            break
        }

        val finalResp = response ?: return WorkerResult.OtherError("no_response")

        // 4. 处理 HTTP 状态码
        val statusCode = finalResp.code
        if (driveAuth != null && statusCode in listOf(401, 403, 404, 410, 429)) {
            finalResp.close()
            return WorkerResult.OtherError(when (statusCode) {
                404, 410 -> "cloud_missing"
                401 -> "needs_auth"
                else -> "http_$statusCode"
            })
        }

        // 403 / 410 -> url_expired -> interrupted
        if (statusCode == 403 || statusCode == 410) {
            finalResp.close()
            TransferLog.w("job=${TransferLog.shortId(job.jobId)} url_expired status=$statusCode")
            return WorkerResult.UrlExpired(statusCode, "url_expired")
        }

        // 416 Range Not Satisfiable
        if (statusCode == 416) {
            finalResp.close()
            if (total > 0 && startOffset == total) {
                TransferLog.i("job=${TransferLog.shortId(job.jobId)} 416 with length==total -> done")
                onProgress(total, total)
                return WorkerResult.Success("download_complete")
            } else {
                if (driveAuth != null && startOffset == 0L) {
                    return WorkerResult.OtherError("invalid_content_range")
                }
                TransferLog.w("job=${TransferLog.shortId(job.jobId)} restart_detected reason=416_mismatch start=$startOffset total=$total")
                raf.channel.truncate(0)
                raf.seek(0)
                // 截断后重新从 0 发起
                return executeDownload(
                    job = job,
                    partFile = partFile,
                    metaFile = metaFile,
                    raf = raf,
                    targetUrl = currentUrl,
                    headers = headers,
                    cookie = cookie,
                    allowedCookieDomains = allowedCookieDomains,
                    policyHosts = policyHosts,
                    storedMeta = currentMeta.copy(total = -1L),
                    mime = mime,
                    policyKey = policyKey,
                    provenance = provenance,
                    driveAuth = driveAuth,
                    onProgress = onProgress,
                )
            }
        }

        var isAppend = false

        if (statusCode == 206) {
            // 206 Partial Content
            val contentRange = finalResp.header("Content-Range")
            val parsedRange = parseContentRange(contentRange)
            val rangeStart = parsedRange?.first ?: -1L
            val rangeTotal = parsedRange?.second ?: -1L

            val startMismatch = rangeStart != startOffset
            val totalMismatch = total > 0 && rangeTotal > 0 && rangeTotal != total

            if (startMismatch || totalMismatch) {
                val reason = if (startMismatch) {
                    "start_mismatch: got $rangeStart expected $startOffset"
                } else {
                    "total_mismatch: got $rangeTotal expected $total"
                }
                TransferLog.i("job=${TransferLog.shortId(job.jobId)} restart_detected reason=$reason")
                finalResp.close()
                if (driveAuth != null && startOffset == 0L) {
                    return WorkerResult.OtherError("invalid_content_range")
                }
                raf.channel.truncate(0)
                raf.seek(0)
                return executeDownload(
                    job = job,
                    partFile = partFile,
                    metaFile = metaFile,
                    raf = raf,
                    targetUrl = currentUrl,
                    headers = headers,
                    cookie = cookie,
                    allowedCookieDomains = allowedCookieDomains,
                    policyHosts = policyHosts,
                    storedMeta = currentMeta.copy(total = -1L),
                    mime = mime,
                    policyKey = policyKey,
                    provenance = provenance,
                    driveAuth = driveAuth,
                    onProgress = onProgress,
                )
            }

            if (total <= 0 && rangeTotal > 0) {
                total = rangeTotal
            }
            etag = finalResp.header("ETag") ?: etag
            lastModified = finalResp.header("Last-Modified") ?: lastModified
            currentMeta = currentMeta.copy(
                url = if (driveAuth == null) currentUrl else currentMeta.url,
                total = total,
                etag = etag,
                lastModified = lastModified,
            )
            TransferMeta.write(metaFile, currentMeta)

            raf.seek(startOffset)
            isAppend = true
        } else if (statusCode in 200..299) {
            // 200 OK (或其它 2xx)
            if (startOffset > 0) {
                TransferLog.i("job=${TransferLog.shortId(job.jobId)} restart_detected reason=server_returned_200_not_206")
                raf.channel.truncate(0)
                raf.seek(0)
                startOffset = 0L
            }
            val contentLength = finalResp.header("Content-Length")?.toLongOrNull() ?: -1L
            total = contentLength
            etag = finalResp.header("ETag")
            lastModified = finalResp.header("Last-Modified")
            currentMeta = currentMeta.copy(
                url = if (driveAuth == null) currentUrl else currentMeta.url,
                total = total,
                etag = etag,
                lastModified = lastModified,
            )
            TransferMeta.write(metaFile, currentMeta)
            raf.seek(0)
        } else if (statusCode in 500..599 || statusCode == 429) {
            finalResp.close()
            return WorkerResult.NetworkError("http_$statusCode")
        } else {
            finalResp.close()
            return WorkerResult.OtherError("http_$statusCode")
        }

        // 5. 存储空间检查：检查剩余空间 >= 剩余字节 + 50MB
        val usableSpace = spaceChecker(targetDir)
        val remainingBytes = if (total > 0 && total > startOffset) (total - startOffset) else 0L
        val requiredSpace = if (driveAuth == null) {
            remainingBytes + EXTRA_STORAGE_MARGIN_BYTES
        } else {
            remainingBytes
        }
        if (usableSpace < requiredSpace) {
            TransferLog.w("job=${TransferLog.shortId(job.jobId)} storage_full: usable=$usableSpace required=$requiredSpace")
            finalResp.close()
            return WorkerResult.StorageFull("storage_full", requiredSpace, usableSpace)
        }

        // 6. 流式写入 .part 并定期上报进度（每 256KB 或 1 秒）
        val body = finalResp.body ?: run {
            finalResp.close()
            return WorkerResult.OtherError("empty_body")
        }

        val inputStream = body.byteStream()
        val buffer = ByteArray(BUFFER_SIZE)
        var bytesWrittenSinceReport = 0L
        var lastReportTime = System.currentTimeMillis()
        var currentBytes = startOffset

        try {
            while (true) {
                if (!coroutineContext.isActive) {
                    activeCall?.cancel()
                    break
                }
                val read: Int
                try {
                    read = inputStream.read(buffer)
                } catch (ioe: IOException) {
                    if (activeCall?.isCanceled() == true || !coroutineContext.isActive) {
                        throw CancellationException("stopped_at=$currentBytes")
                    }
                    if (isNetworkException(ioe)) {
                        val reason = if (driveAuth == null) ioe.message ?: "network_error" else "network_error"
                        TransferLog.w("job=${TransferLog.shortId(job.jobId)} network error: $reason")
                        return WorkerResult.NetworkError(reason)
                    }
                    throw ioe
                }
                if (read == -1) break

                try {
                    raf.write(buffer, 0, read)
                } catch (ioe: IOException) {
                    val msg = ioe.message ?: ""
                    if (msg.contains("ENOSPC", ignoreCase = true) || msg.contains("No space left", ignoreCase = true)) {
                        TransferLog.w("job=${TransferLog.shortId(job.jobId)} storage_full on write: $msg")
                        return WorkerResult.StorageFull("storage_full")
                    }
                    throw ioe
                }

                currentBytes += read
                bytesWrittenSinceReport += read
                val now = System.currentTimeMillis()
                if (bytesWrittenSinceReport >= PROGRESS_REPORT_BYTES || now - lastReportTime >= PROGRESS_REPORT_INTERVAL_MS) {
                    onProgress(currentBytes, total)
                    bytesWrittenSinceReport = 0L
                    lastReportTime = now
                }
            }
        } finally {
            try {
                inputStream.close()
            } catch (_: Throwable) {}
            try {
                body.close()
            } catch (_: Throwable) {}
            finalResp.close()
        }

        // 7. 收尾：比对文件大小
        val finalLength = partFile.length()
        onProgress(finalLength, if (total > 0) total else finalLength)

        if (!coroutineContext.isActive || activeCall?.isCanceled() == true) {
            throw CancellationException("stopped_at=$finalLength")
        }

        if (total > 0 && finalLength != total) {
            TransferLog.w("job=${TransferLog.shortId(job.jobId)} length_mismatch: got $finalLength expected $total")
            return WorkerResult.OtherError("length_mismatch: got $finalLength expected $total")
        }

        TransferLog.i("job=${TransferLog.shortId(job.jobId)} download completed successfully (size=$finalLength)")
        return WorkerResult.Success("download_complete")
    }
}

