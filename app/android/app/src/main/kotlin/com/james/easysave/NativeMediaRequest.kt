package com.james.easysave

import android.media.MediaDataSource
import com.bbflight.background_downloader.MediaPolicyRedirects
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.util.Locale

/** Native consumer of the Dart policy's cookie-free request declaration. */
internal class NativeMediaRequest(
    private val raw: Map<*, *>?,
    private val field: String,
    private val rejected: (String, String, String, String) -> Unit,
) {
    private val localImagePath = raw?.get("localImagePath") as? String
    private val sharedImageKey = raw?.get("sharedImageKey") as? String
    val cacheKey = (raw?.get("cacheKey") as? String)?.takeIf { it.matches(Regex("[a-f0-9]{64}")) }
    val cacheLabel = (raw?.get("cacheIdentity") as? String)?.takeIf { it.matches(Regex("[A-Za-z0-9_:.-]{1,180}")) } ?: cacheKey ?: "unbound"
    fun bitmapKey(width: Int) = cacheKey?.let { "$it:$width" }
    fun memoryExpiry() = minOf(expiresAtMs ?: Long.MAX_VALUE, System.currentTimeMillis() + 600_000L)
    fun canUseMemory() = expiresAtMs == null || expiresAtMs > System.currentTimeMillis()
    fun imageAsync(complete: (ByteArray?, Exception?) -> Unit) {
        if (!canUseMemory()) { complete(null, Rejected("REQUEST_EXPIRED", diagnosticHost)); return }
        if (sharedImageKey != null) {
            SharedPreviewBridge.imageAsync(cacheKey, sharedImageKey, cacheLabel) { complete(it, null) }
        } else NativeThumbBitmaps.legacyNetwork.execute {
            try { complete(readImage(), null) } catch (error: Exception) { complete(null, error) }
        }
    }
    val requiresAppPreview: Boolean = sharedImageKey == null && localImagePath == null && (raw == null || raw["requiresAppPreview"] == true)
    /** Identity of a video in the preview cache, shared with the viewer of the App. */
    val streamKey = (raw?.get("streamKey") as? String)?.takeIf { it.length in 1..300 }
    val url: String = raw?.get("url") as? String ?: ""
    private val headers = raw?.get("headers") as? Map<*, *> ?: emptyMap<Any, Any>()
    private val hosts = raw?.get("mediaHosts") as? List<*> ?: emptyList<Any>()
    private val expiresAtMs = (raw?.get("expiresAtMs") as? Number)?.toLong()
    @Volatile private var pendingRange: String? = null

    val diagnosticHost: String
        get() = runCatching { URI(url).host?.lowercase(Locale.ROOT) }
            .getOrNull()?.takeIf { it.matches(Regex("[a-z0-9.-]{1,253}")) } ?: "unknown"

    val diagnosticHeaderNames: String
        get() = headers.keys.mapNotNull { (it as? String)?.lowercase(Locale.ROOT) }
            .filter { it in MediaPolicyRedirects.PERMITTED_HEADERS }
            .sorted().joinToString(",").ifEmpty { "none" }

    internal class Rejected(val code: String, val host: String) : IOException("$code host=$host")

    private fun deny(code: String, host: String, address: String = url): Nothing {
        val safeHost = host.lowercase(Locale.ROOT).takeIf {
            it.matches(Regex("[a-z0-9.:-]{1,253}"))
        } ?: ""
        val shape = when {
            address.isEmpty() -> "empty"
            address.startsWith("//") -> "protocol-relative"
            else -> Regex("^([A-Za-z][A-Za-z0-9+.-]*):").find(address)?.let {
                "scheme=${it.groupValues[1].lowercase(Locale.ROOT)}"
            } ?: "relative"
        }
        rejected(code, safeHost, field, shape)
        throw Rejected(code, safeHost)
    }

    internal fun checkedUri(address: String): URI {
        val uri = runCatching { URI(address) }.getOrNull()
            ?: deny("REQUEST_URL_REJECTED", "", address)
        val host = uri.host?.lowercase(Locale.ROOT) ?: ""
        if (uri.scheme?.lowercase(Locale.ROOT) != "https" || host.isEmpty() ||
            uri.rawUserInfo != null || uri.rawAuthority?.contains('@') == true
        ) deny("REQUEST_URL_REJECTED", host, address)
        val accepted = hosts.any { rule ->
            val map = rule as? Map<*, *> ?: return@any false
            val domain = (map["domain"] as? String)?.lowercase(Locale.ROOT) ?: return@any false
            host == domain || (map["includeSubdomains"] == true && host.endsWith(".$domain"))
        }
        if (!accepted) deny("REQUEST_HOST_REJECTED", host)
        if (expiresAtMs != null && expiresAtMs <= System.currentTimeMillis()) {
            deny("REQUEST_EXPIRED", host)
        }
        return uri
    }

    internal fun checkedHeaders(host: String): Map<String, String> {
        val names = mapOf(
            "referer" to "Referer", "origin" to "Origin",
            "user-agent" to "User-Agent", "range" to "Range",
            "accept-encoding" to "Accept-Encoding",
            "if-range" to "If-Range",
        )
        val result = LinkedHashMap<String, String>()
        for ((rawName, rawValue) in headers) {
            val normalized = (rawName as? String)?.lowercase(Locale.ROOT)
            val name = names[normalized] ?: deny("REQUEST_HEADER_REJECTED", host)
            val value = rawValue as? String ?: deny("REQUEST_HEADER_REJECTED", host)
            val allowedValues = MediaPolicyRedirects.PERMITTED_VALUES[normalized]
            if (value.any { it == '\r' || it == '\n' || it == '\u0000' } ||
                result.containsKey(name) ||
                (allowedValues != null && value.lowercase(Locale.ROOT) !in allowedValues) ||
                (normalized == "if-range" && !MediaPolicyRedirects.isPermittedIfRange(value))
            ) {
                deny("REQUEST_HEADER_REJECTED", host)
            }
            result[name] = value
        }
        return result
    }

    private fun <T> execute(read: (HttpURLConnection) -> T): T {
        if (requiresAppPreview) deny("REQUEST_COOKIE_REQUIRED", "")
        var current = url
        for (hop in 0..5) {
            val uri = checkedUri(current)
            val headers = checkedHeaders(uri.host)
            val connection = URL(current).openConnection() as HttpURLConnection
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 8000
                connection.readTimeout = 12000
                for ((name, value) in headers) connection.setRequestProperty(name, value)
                pendingRange?.let { connection.setRequestProperty("Range", it) }
                val status = connection.responseCode
                if (status in 300..399) {
                    val location = connection.getHeaderField("Location")
                    if (location == null || hop == 5) deny("REQUEST_REDIRECT_REJECTED", uri.host)
                    current = runCatching { uri.resolve(location).toString() }.getOrNull()
                        ?: deny("REQUEST_REDIRECT_REJECTED", uri.host)
                    continue
                }
                if (status !in 200..299) throw IOException("HTTP_$status")
                return read(connection)
            } finally {
                connection.disconnect()
            }
        }
        deny("REQUEST_REDIRECT_REJECTED", "")
    }

    fun readImage(maxBytes: Int = 25 * 1024 * 1024): ByteArray {
        if (sharedImageKey != null) return SharedPreviewBridge.imageKey(sharedImageKey)
            ?: throw IOException("CACHE_MISS")
        if (localImagePath != null) return SharedPreviewBridge.image(localImagePath)
            ?: throw IOException("CACHE_MISS")
        return execute { connection ->
        connection.inputStream.use { stream ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val count = stream.read(buffer)
                if (count < 0) break
                if (output.size() + count > maxBytes) throw IOException("IMAGE_TOO_LARGE")
                output.write(buffer, 0, count)
            }

            output.toByteArray()
        }
    }

    }

    fun readRange(offset: Long, length: Int): ByteArray {
        pendingRange = "bytes=$offset-${offset + length - 1}"
        return try {
            execute { connection ->
                connection.inputStream.use { input ->
                    val output = ByteArrayOutputStream()
                    val buffer = ByteArray(64 * 1024)
                    var remainingOffset = if (connection.responseCode == 200) offset else 0L
                    while (remainingOffset > 0) {
                        val skipped = input.skip(remainingOffset)
                        if (skipped <= 0) break
                        remainingOffset -= skipped
                    }
                    while (output.size() < length) {
                        val count = input.read(
                            buffer,
                            0,
                            minOf(buffer.size, length - output.size()),
                        )
                        if (count < 0) break
                        output.write(buffer, 0, count)
                    }
                    output.toByteArray()
                }
            }
        } finally {
            pendingRange = null
        }
    }

    /** Size from a one-byte request, or null when the server does not tell. */
    fun videoSize(): Long? {
        pendingRange = "bytes=0-0"
        return try {
            execute { connection ->
                if (connection.responseCode == 206) {
                    connection.getHeaderField("Content-Range")?.substringAfterLast('/')?.toLongOrNull()
                } else {
                    connection.contentLengthLong.takeIf { it > 0 }
                }
            }
        } finally {
            pendingRange = null
        }
    }

    /**
     * [admit] throws when the transfer may not go on over the current network.
     * [reserve] claims storage before the bytes are written; it throws when there is none.
     */
    fun writeVideo(
        file: File,
        maxBytes: Long = 250L * 1024 * 1024,
        admit: () -> Unit = {},
        reserve: (Long) -> Unit = {},
    ) = execute { connection ->
        var total = 0L
        var checked = 0L
        admit()
        var reserved = connection.contentLengthLong.coerceAtLeast(0L)
        if (reserved > maxBytes) throw IOException("VIDEO_TOO_LARGE")
        reserve(reserved)
        file.outputStream().use { output ->
            connection.inputStream.use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    total += count
                    if (total - checked >= 1024 * 1024) {
                        checked = total
                        admit()
                    }
                    if (total > maxBytes) throw IOException("VIDEO_TOO_LARGE")
                    if (total > reserved) {
                        reserved = minOf(maxBytes, total + 1024 * 1024)
                        reserve(reserved)
                    }
                    output.write(buffer, 0, count)
                }
            }
        }
    }
}

internal class NativePreviewDataSource(private val request: NativeMediaRequest) : MediaDataSource() {
    override fun getSize(): Long = -1L

    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (size <= 0) return 0
        val bytes = request.readRange(position, size)
        if (bytes.isEmpty()) return -1
        bytes.copyInto(buffer, offset)
        return bytes.size
    }

    override fun close() = Unit
}
