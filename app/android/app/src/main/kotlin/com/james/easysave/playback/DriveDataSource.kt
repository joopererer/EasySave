package com.james.easysave.playback

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import com.james.easysave.drive.DriveTokenProvider
import com.james.easysave.drive.DriveApiException
import kotlinx.coroutines.Job
import kotlinx.coroutines.runBlocking
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.json.JSONObject
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean

internal class PlaybackFailure(val reason: String, val status: Int = 0) : IOException(reason)

internal data class Revision(val version: Long, val size: Long, val head: String, val md5: String)

// Shared across extractor reopens. Never expose the Drive URI to Media3.
internal class DriveStream(
    val asset: String,
    file: String,
    private val tokens: DriveTokenProvider,
    private val client: OkHttpClient,
    private val checkAccess: () -> Unit,
    private val expectedSize: Long? = null,
    private val expectedMd5: String? = null,
    private val onChanged: () -> Unit = {},
    private val http: (Int) -> Unit = {},
) {
    private val api = "https://www.googleapis.com/drive/v3/files".toHttpUrl()
        .newBuilder().addPathSegment(file).build()
    private val metadata = api.newBuilder().addQueryParameter("fields",
        "id,appProperties,trashed,capabilities(canDownload),size,mimeType,version,headRevisionId,md5Checksum").build()
    private val media = api.newBuilder().addQueryParameter("alt", "media").build()
    private val cancelled = AtomicBoolean()
    private var revision: Revision? = null
    private val authorization = Job()

    init {
        require(file.matches(Regex("[a-zA-Z0-9_-]+")))
        require(!client.followRedirects && !client.retryOnConnectionFailure)
    }

    fun cancel() {
        cancelled.set(true)
        authorization.cancel()
        client.dispatcher.cancelAll()
    }

    fun guard() {
        if (cancelled.get() || Thread.currentThread().isInterrupted) throw PlaybackFailure("cancelled")
        checkAccess()
    }

    inner class Reader {
        @Volatile private var closed = false
        @Volatile private var call: Call? = null

        fun close() {
            closed = true
            call?.cancel()
        }

        fun check() {
            if (closed) throw PlaybackFailure("cancelled")
            guard()
        }

        private fun token(stale: String? = null): String {
            check()
            return try {
                runBlocking(authorization) {
                    if (stale == null) tokens.getAccessToken() else tokens.refreshAccessToken(stale)
                }
            } catch (e: Exception) {
                check()
                if (e is PlaybackFailure) throw e
                if (stale != null) throw PlaybackFailure("auth", 401)
                if (e is DriveApiException && e.code == "needs_auth") throw PlaybackFailure("auth")
                throw PlaybackFailure("io")
            }
        }

        private fun <T> request(start: HttpUrl, range: String?, consume: (Response) -> T): T {
            var url = start
            var refreshed = false
            var bearer = token()
            val visited = mutableSetOf<HttpUrl>()
            while (true) {
                check()
                val authorized = url == start
                if (!url.isHttps || url.port != 443 || url.username.isNotEmpty() ||
                    url.password.isNotEmpty() || url.fragment != null ||
                    (!authorized && !url.host.endsWith(".googleusercontent.com") &&
                        url.host != "drive.usercontent.google.com") ||
                    !visited.add(url) || visited.size > 6) throw PlaybackFailure("redirect")
                val request = Request.Builder().url(url).header("Accept-Encoding", "identity").apply {
                    if (authorized) header("Authorization", "Bearer $bearer")
                    if (range != null) header("Range", range)
                }.build()
                val next = client.newCall(request)
                call = next
                check()
                var refresh = false
                next.execute().use { r ->
                    check()
                    http(r.code)
                    when (r.code) {
                        301, 302, 303, 307, 308 -> {
                            val location = r.header("Location") ?: throw PlaybackFailure("redirect", r.code)
                            if ('@' in location.substringBefore('?') || '\\' in location)
                                throw PlaybackFailure("redirect", r.code)
                            url = url.resolve(location) ?: throw PlaybackFailure("redirect", r.code)
                        }
                        401 -> {
                            if (!authorized) throw PlaybackFailure("missing", 401)
                            if (refreshed) throw PlaybackFailure("auth", 401)
                            refreshed = true
                            refresh = true
                        }
                        403 -> {
                            val reason = if (r.peekBody(4096).string().contains("ratelimit", true))
                                "quota" else "permission"
                            throw PlaybackFailure(reason, 403)
                        }
                        404 -> throw PlaybackFailure("missing", 404)
                        429 -> throw PlaybackFailure("quota", 429)
                        else -> {
                            val result = consume(r)
                            check()
                            return result
                        }
                    }
                }
                if (refresh) {
                    bearer = token(bearer)
                    visited.clear()
                    url = start
                }
            }
        }

        fun verify(): Revision = request(metadata, null) { r ->
            if (r.code != 200) throw PlaybackFailure("http", r.code)
            val json = JSONObject(r.peekBody(65536).string())
            if (json.optBoolean("trashed")) throw PlaybackFailure("trashed")
            val props = json.optJSONObject("appProperties")
            if (json.optString("id") != api.pathSegments.last() || props?.optString("assetId") != asset ||
                props.optString("kind") != "media") throw PlaybackFailure("binding")
            if (json.optJSONObject("capabilities")?.optBoolean("canDownload") != true)
                throw PlaybackFailure("permission")
            if (json.optString("mimeType") != "video/mp4") throw PlaybackFailure("format")
            val current = Revision(json.optString("version").toLongOrNull() ?: 0,
                json.optString("size").toLongOrNull() ?: 0, json.optString("headRevisionId"),
                json.optString("md5Checksum"))
            if (current.version <= 0 || current.size <= 0 ||
                (revision != null && revision != current) ||
                (expectedSize != null && expectedSize != current.size) ||
                (expectedMd5 != null && !expectedMd5.equals(current.md5, true))) {
                cancel()
                onChanged()
                throw PlaybackFailure("changed")
            }
            revision = current
            current
        }

        fun window(offset: Long, count: Int): ByteArray {
            val before = verify()
            val interval = "$offset-${offset + count - 1}"
            val bytes = request(media, "bytes=$interval") { r ->
                if (r.code != 206 || r.headers("Content-Range") != listOf("bytes $interval/${before.size}") ||
                    r.headers("Content-Encoding").any { !it.equals("identity", true) } ||
                    r.headers("Content-Length").let { it.isNotEmpty() && it != listOf(count.toString()) })
                    throw PlaybackFailure("range", r.code)
                val source = r.body.source()
                if (!source.request(count.toLong())) throw PlaybackFailure("range", 206)
                val data = source.readByteArray(count.toLong())
                if (!source.exhausted()) throw PlaybackFailure("range", 206)
                data
            }
            // No assumption that the metadata ETag also describes alt=media.
            verify()
            return bytes
        }
    }
}

internal class DriveDataSource(private val stream: DriveStream) : BaseDataSource(true) {
    @Volatile private var reader: DriveStream.Reader? = null
    private var uri: Uri? = null
    private var offset = 0L
    private var remaining = 0L
    private var bytes = ByteArray(0)
    private var cursor = 0

    private inline fun <T> sanitized(block: () -> T): T = try {
        block()
    } catch (e: PlaybackFailure) {
        throw e
    } catch (e: DataSourceException) {
        throw e
    } catch (_: Exception) {
        throw PlaybackFailure("io")
    }

    override fun open(dataSpec: DataSpec): Long = sanitized {
        transferInitializing(dataSpec)
        val active = stream.Reader()
        reader = active
        val size = active.verify().size
        offset = dataSpec.position
        if (offset > size) throw DataSourceException(androidx.media3.common.PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        remaining = size - offset
        if (dataSpec.length != C.LENGTH_UNSET.toLong()) remaining = minOf(remaining, dataSpec.length)
        active.check()
        uri = dataSpec.uri
        transferStarted(dataSpec)
        if (dataSpec.length == C.LENGTH_UNSET.toLong()) remaining else dataSpec.length
    }

    override fun getUri() = uri

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int = sanitized {
        if (length == 0) return 0
        val active = reader ?: throw PlaybackFailure("cancelled")
        active.check()
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        if (cursor == bytes.size) {
            bytes = active.window(this.offset, minOf(remaining, 1048576L).toInt())
            cursor = 0
        }
        active.check()
        val n = minOf(length, bytes.size - cursor)
        bytes.copyInto(buffer, offset, cursor, cursor + n)
        cursor += n
        this.offset += n
        remaining -= n
        bytesTransferred(n)
        n
    }

    override fun close() {
        reader?.close()
        reader = null
        bytes = ByteArray(0)
        cursor = 0
        if (uri != null) {
            uri = null
            transferEnded()
        }
    }
}
