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
import java.util.concurrent.atomic.AtomicLong

internal class PlaybackFailure(val reason: String, val status: Int = 0) : IOException(reason)

internal class MediaRead {
    companion object { private val sequence = AtomicLong() }
    val id = sequence.incrementAndGet()
    val bytes = AtomicLong()
}

internal data class Revision(val version: Long, val size: Long, val head: String, val md5: String) {
    // Drive's version also advances on metadata edits. Only fall back to
    // that broader validator if Drive supplied neither content identifier.
    val contentKey = when {
        md5.isNotBlank() -> "md5:$size:${md5.lowercase()}"
        head.isNotBlank() -> "head:$size:$head"
        else -> "version:$size:$version"
    }
}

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
    private val onMetadata: (Long) -> Unit = {},
    private var cache: PlaybackCache.Session? = null,
    private val onCache: (String, Long) -> Unit = { _, _ -> },
    private val cacheOnly: Boolean = false,
    private val resolvedCache: ((String) -> PlaybackCache.Session)? = null,
    private val onDuration: ((Long) -> Unit)? = null,
) {
    private val files = "https://www.googleapis.com/drive/v3/files".toHttpUrl()
    private var fileId = file
    private val api get() = files.newBuilder().addPathSegment(fileId).build()
    private val metadata get() = api.newBuilder().addQueryParameter("fields",
        "id,appProperties,trashed,capabilities(canDownload),size,mimeType,version,headRevisionId,md5Checksum" +
            if (onDuration != null) ",videoMediaMetadata(durationMillis)" else "").build()
    private val media get() = api.newBuilder().addQueryParameter("alt", "media").build()
    private val cancelled = AtomicBoolean()
    @Volatile private var revision: Revision? = null
    private val metadataRequested = AtomicBoolean()
    private val authorization = Job()

    init {
        require(file.matches(Regex("[a-zA-Z0-9_-]+")) ||
            (file.isEmpty() && asset.endsWith(":live_video") && !cacheOnly))
        require(!client.followRedirects && !client.retryOnConnectionFailure)
    }

    // Loader threads wait here. A pause cancels even calls whose headers
    // have already arrived and which have left OkHttp's dispatcher.
    private val lock = Object()
    @Volatile private var generation = 0L
    private var paused = false
    private val active = mutableSetOf<Call>()

    fun pause() {
        val calls = synchronized(lock) {
            if (paused) return
            paused = true
            generation++
            active.toList()
        }
        calls.forEach { it.cancel() }
    }

    fun resume() = synchronized(lock) {
        paused = false
        lock.notifyAll()
    }

    private var totalRead = 0L

    fun cancel(snapshot: (Long, Long) -> Unit = { _, _ -> }): Long {
        val calls = synchronized(lock) {
            cancelled.set(true)
            lock.notifyAll()
            active.toList()
        }
        calls.forEach { it.cancel() }
        authorization.cancel()
        calls.forEach { call ->
            call.request().tag(MediaRead::class.java)?.let { snapshot(it.id, it.bytes.get()) }
        }
        return totalRead
    }

    inner class Reader {
        @Volatile private var closed = false
        @Volatile private var call: Call? = null
        private var response: Response? = null
        private var epoch = -1L
        private var verifiedEpoch = -1L
        private var disk = cache
        private var cached: ByteArray? = null
        private var prefetched = false
        private var cursor = 0
        private var rangeLeft = 0L
        private var staged: ByteArray? = null
        private var filled = 0
        private var hits = 0L
        private var missed = false
        private var reported = false

        fun close() {
            closed = true
            synchronized(lock) { lock.notifyAll() }
            finish()
            reportCache()
        }

        private fun reportCache() {
            if (cache == null || reported || (hits == 0L && !missed)) return
            reported = true
            onCache(when {
                hits == 0L -> "miss"
                missed -> "partial"
                else -> "hit"
            }, hits)
        }

        private fun finish() {
            cached = null
            prefetched = false
            staged = null
            filled = 0
            rangeLeft = 0
            call?.let {
                it.cancel()
                synchronized(lock) { active.remove(it) }
            }
            call = null
            response?.close()
            response = null
        }

        fun check() {
            // Network changes revoke the stream through the session callback.
            // Avoid binder calls for every small MP4 extractor read.
            if (closed || cancelled.get() || Thread.currentThread().isInterrupted)
                throw PlaybackFailure("cancelled")
        }

        private fun awaitPlayback(): Long {
            val value = synchronized(lock) {
                while (paused && !closed && !cancelled.get()) lock.wait()
                generation
            }
            check()
            return value
        }

        private inline fun <T> whilePlaying(action: () -> T): T {
            while (true) {
                val current = awaitPlayback()
                if (epoch != current) {
                    finish()
                    epoch = current
                }
                try {
                    val result = action()
                    check()
                    if (generation == current) return result
                } catch (e: IOException) {
                    if (e is PlaybackFailure) throw e
                    check()
                    if (generation == current) throw e
                }
                finish()
            }
        }

        private fun token(stale: String? = null): String {
            check()
            checkAccess()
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
            if (cacheOnly && (range != null || !metadataRequested.compareAndSet(false, true)))
                throw PlaybackFailure("confirm")
            var url = start
            var refreshed = false
            var bearer = token()
            val visited = mutableSetOf<HttpUrl>()
            while (true) {
                check()
                checkAccess()
                val authorized = url == start
                if (!url.isHttps || url.port != 443 || url.username.isNotEmpty() ||
                    url.password.isNotEmpty() || url.fragment != null ||
                    (!authorized && !url.host.endsWith(".googleusercontent.com") &&
                        url.host != "drive.usercontent.google.com") ||
                    !visited.add(url) || visited.size > 6) throw PlaybackFailure("redirect")
                val request = Request.Builder().url(url).header("Accept-Encoding", "identity").apply {
                    if (authorized) header("Authorization", "Bearer $bearer")
                    if (range != null) {
                        header("Range", range)
                        val read = MediaRead()
                        tag(MediaRead::class.java, read)
                        tag(AtomicLong::class.java, read.bytes)
                    }
                }.build()
                val next = client.newCall(request)
                synchronized(lock) {
                    if (closed || cancelled.get()) throw PlaybackFailure("cancelled")
                    if (paused || epoch != generation) throw IOException()
                    call = next
                    active.add(next)
                }
                check()
                var refresh = false
                val r = next.execute()
                try {
                    check()
                    checkAccess()
                    if (cacheOnly && r.code == 401) {
                        // Refresh for the next explicit attempt, without a second
                        // Drive request under the metadata-only exception.
                        token(bearer)
                        throw PlaybackFailure("retry", 401)
                    }
                    if (cacheOnly && r.isRedirect) throw PlaybackFailure("redirect", r.code)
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
                } finally {
                    if (response !== r) {
                        r.close()
                        synchronized(lock) { active.remove(next) }
                        call = null
                    }
                }
                if (refresh) {
                    bearer = token(bearer)
                    visited.clear()
                    url = start
                }
            }
        }

        fun open(): Revision = whilePlaying { verify() }

        private fun verify(): Revision {
            if (fileId.isEmpty()) {
                val escaped = asset.replace("\\", "\\\\").replace("'", "\\'")
                val search = files.newBuilder()
                    .addQueryParameter("q", "trashed=false and appProperties has { key='kind' and value='media' } " +
                        "and appProperties has { key='assetId' and value='$escaped' }")
                    .addQueryParameter("pageSize", "2")
                    .addQueryParameter("fields", "nextPageToken,incompleteSearch,files(id)").build()
                fileId = request(search, null) { r ->
                    if (r.code != 200) throw PlaybackFailure("http", r.code)
                    val json = JSONObject(r.peekBody(65536).string())
                    val matches = json.optJSONArray("files")
                    if (json.optBoolean("incompleteSearch") || json.optString("nextPageToken").isNotEmpty() ||
                        matches?.length() != 1) throw PlaybackFailure("binding")
                    matches.getJSONObject(0).optString("id").takeIf { it.matches(Regex("[a-zA-Z0-9_-]+")) }
                        ?: throw PlaybackFailure("binding")
                }
            }
            if (cacheOnly) revision?.let {
                checkAccess()
                verifiedEpoch = epoch
                return it
            }
            return fetchRevision()
        }

        private fun fetchRevision(): Revision = request(metadata, null) { r ->
            if (r.code != 200) throw PlaybackFailure("http", r.code)
            val json = JSONObject(r.peekBody(65536).string())
            if (json.optBoolean("trashed")) throw PlaybackFailure("trashed")
            val props = json.optJSONObject("appProperties")
            if (json.optString("id") != api.pathSegments.last() || props?.optString("assetId") != asset ||
                props.optString("kind") != "media") throw PlaybackFailure("binding")
            if (json.optJSONObject("capabilities")?.optBoolean("canDownload") != true)
                throw PlaybackFailure("permission")
            if (json.optString("mimeType") != "video/mp4") throw PlaybackFailure("format")
            if (asset.endsWith(":live_video") && props.optString("role", "live_video") != "live_video")
                throw PlaybackFailure("binding")
            val current = Revision(json.optString("version").toLongOrNull() ?: 0,
                json.optString("size").toLongOrNull() ?: 0, json.opt("headRevisionId") as? String ?: "",
                json.opt("md5Checksum") as? String ?: "")
            if (disk == null && cache == null && resolvedCache != null) {
                cache = resolvedCache.invoke(fileId)
                disk = cache
            }
            try {
                disk?.bind(current)
            } catch (_: IOException) {
                disk = null
            }
            if (current.version <= 0 || current.size <= 0 ||
                revision?.let { it.contentKey != current.contentKey } == true ||
                (expectedSize != null && expectedSize != current.size) ||
                (expectedMd5 != null && !expectedMd5.equals(current.md5, true))) {
                cancel()
                onChanged()
                throw PlaybackFailure("changed")
            }
            if (revision == null) onMetadata(current.size)
            json.optJSONObject("videoMediaMetadata")?.optLong("durationMillis")?.takeIf { it > 0 }
                ?.let { onDuration?.invoke(it) }
            revision = current
            verifiedEpoch = epoch
            current
        }

        fun read(buffer: ByteArray, start: Int, length: Int, offset: Long, remaining: Long): Int =
            whilePlaying {
                if (verifiedEpoch != epoch) verify()
                if (rangeLeft == 0L) {
                    val slice = try {
                        disk?.lookup(offset, remaining)
                    } catch (_: IOException) {
                        disk = null
                        null
                    }
                    rangeLeft = slice?.length ?: remaining
                    cached = slice?.bytes
                    prefetched = false
                    cursor = 0
                    if (cached == null) {
                        if (cacheOnly) throw PlaybackFailure("confirm")
                        missed = true
                        if (rangeLeft == remaining) reportCache()
                    }
                }
                // MP4 extractors can stop at the last sample, before EOF. Finish
                // the short tail on the loader thread while the call is live.
                if (disk != null && cached == null && rangeLeft < PlaybackCache.BLOCK &&
                    offset + rangeLeft == revision?.size) {
                    val tail = readTail(offset)
                    cached = tail
                    prefetched = true
                    cursor = 0
                    rangeLeft = tail.size.toLong()
                }
                val count = minOf(length.toLong(), rangeLeft).toInt()
                cached?.let {
                    it.copyInto(buffer, start, cursor, cursor + count)
                    cursor += count
                    if (!prefetched) hits += count
                    if (count.toLong() == remaining) reportCache()
                    rangeLeft -= count
                    if (rangeLeft == 0L) cached = null
                    return@whilePlaying count
                }
                val r = response ?: openRange(offset, rangeLeft)
                val source = r.body.source()
                val n = readMedia(r, buffer, start, count)
                if (n.toLong() == rangeLeft && !source.exhausted()) throw PlaybackFailure("range", 206)
                check()
                if (disk != null) stage(buffer, start, n, offset)
                rangeLeft -= n
                if (rangeLeft == 0L) finish()
                n
            }

        private fun readMedia(r: Response, data: ByteArray, offset: Int, length: Int): Int {
            check()
            // Never hold the cancellation lock over a blocking socket read.
            val n = r.body.source().read(data, offset, length)
            synchronized(lock) {
                check()
                if (n <= 0) throw PlaybackFailure("range", 206)
                totalRead += n
                r.request.tag(MediaRead::class.java)?.bytes?.addAndGet(n.toLong())
            }
            return n
        }

        private fun readTail(offset: Long): ByteArray {
            val r = response ?: openRange(offset, rangeLeft)
            val source = r.body.source()
            val data = ByteArray(rangeLeft.toInt())
            var used = 0
            while (used < data.size) {
                check()
                if (epoch != generation) throw IOException()
                val n = readMedia(r, data, used, data.size - used)
                used += n
            }
            if (!source.exhausted()) throw PlaybackFailure("range", 206)
            check()
            checkAccess()
            stage(data, 0, used, offset)
            finish()
            return data
        }

        // Keep the HTTP response open across disk blocks. A short read,
        // pause or cancellation discards only the unfinished block.
        private fun stage(data: ByteArray, start: Int, n: Int, offset: Long) {
            var copied = 0
            while (copied < n) {
                val block = staged ?: ByteArray(minOf(PlaybackCache.BLOCK.toLong(), rangeLeft - copied).toInt())
                    .also { staged = it }
                val take = minOf(n - copied, block.size - filled)
                data.copyInto(block, filled, start + copied, start + copied + take)
                copied += take
                filled += take
                if (filled == block.size) {
                    try {
                        disk?.store(offset + copied - filled, block)
                    } catch (_: IOException) {
                        disk = null
                        return
                    }
                    staged = null
                    filled = 0
                }
            }
        }

        private fun openRange(offset: Long, remaining: Long): Response {
            // Drive 206 responses have no revision validator. Recheck once
            // when resuming an interrupted HTTP stream, never per buffer.
            val file = if (verifiedEpoch != epoch) verify() else revision ?: throw PlaybackFailure("binding")
            val interval = "$offset-${offset + (remaining - 1)}"
            return request(media, "bytes=$interval") { r ->
                if (r.code != 206 || r.headers("Content-Range") != listOf("bytes $interval/${file.size}") ||
                    r.headers("Content-Encoding").any { !it.equals("identity", true) } ||
                    r.headers("Content-Length").let { it.isNotEmpty() && it != listOf(remaining.toString()) } ||
                    r.body.contentLength().let { it >= 0 && it != remaining })
                    throw PlaybackFailure("range", r.code)
                response = r
                r
            }
        }
    }
}

internal class DriveDataSource(private val stream: DriveStream) : BaseDataSource(true) {
    @Volatile private var reader: DriveStream.Reader? = null
    private var uri: Uri? = null
    private var offset = 0L
    private var remaining = 0L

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
        val size = active.open().size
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
        val n = active.read(buffer, offset, length, this.offset, remaining)
        this.offset += n
        remaining -= n
        bytesTransferred(n)
        n
    }

    override fun close() {
        reader?.close()
        reader = null
        if (uri != null) {
            uri = null
            transferEnded()
        }
    }
}
