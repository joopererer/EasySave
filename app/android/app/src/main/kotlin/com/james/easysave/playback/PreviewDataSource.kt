package com.james.easysave.playback

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import com.james.easysave.NativeMediaRequest
import okhttp3.Call
import okhttp3.CookieJar
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.URI
import java.util.concurrent.TimeUnit

/**
 * Anonymous reads of one platform video. It knows nothing about Drive: no
 * account, token, session or cookie can reach it.
 *
 * Every hop is checked against the hosts and headers its site declared, and
 * [admit] is asked before every request, so that no byte crosses a metered
 * network without consent.
 *
 * Until [play] the stream only reads ahead: it stops after [PRELOAD] bytes from
 * the network, however the player buffers.
 */
internal class PreviewStream(
    private val request: NativeMediaRequest,
    private val client: OkHttpClient,
    cache: PlaybackCache.Session?,
    private val admit: () -> Unit,
    knownSize: Long = 0,
    private val onStarved: () -> Unit = {},
    private val onSize: (Long) -> Unit = {},
) {
    companion object {
        const val PRELOAD = 2L * 1024 * 1024
        /**
         * One request on a metered network. A server keeps sending what was asked
         * for while the player rests: up to 16 MB with HTTP/2.
         */
        const val METERED_REQUEST = 2L * 1024 * 1024
        private const val MAX_REDIRECTS = 5

        /** For players outside an activity, which come and go with the overlay. */
        val shared: OkHttpClient by lazy { client() }

        fun client(): OkHttpClient = OkHttpClient.Builder()
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .cookieJar(CookieJar.NO_COOKIES).cache(null)
            .connectTimeout(8, TimeUnit.SECONDS).readTimeout(12, TimeUnit.SECONDS)
            .build()
    }

    @Volatile private var disk = cache
    @Volatile var size = knownSize
        private set
    /** Next byte the player wants. */
    @Volatile var position = 0L
        private set
    @Volatile var networkBytes = 0L
        private set
    /** Asks for no more than [METERED_REQUEST] at a time. */
    @Volatile var economical = false
    /** Whether playing it again needs no network. */
    val replayable get() = disk != null && size in 1L..PlaybackCache.LIMIT

    private val lock = Object()
    private val active = mutableSetOf<Call>()
    @Volatile private var generation = 0L
    @Volatile private var cancelled = false
    private var paused = false
    private var limited = true
    private var preloaded = 0L

    init {
        require(!client.followRedirects && !client.followSslRedirects && client.cookieJar == CookieJar.NO_COOKIES)
        if (size > 0) bind()
    }

    private fun bind() {
        try {
            disk?.bind(Revision(1, size, "", ""))
        } catch (_: IOException) {
            disk = null
        }
    }

    private fun interrupt(change: () -> Unit) {
        val calls = synchronized(lock) {
            change()
            generation++
            lock.notifyAll()
            active.toList()
        }
        calls.forEach { it.cancel() }
    }

    /** Stops the network until [play] or [preload]. The loader waits. */
    fun pause() {
        synchronized(lock) { if (paused) return }
        interrupt { paused = true }
    }

    /** Reads as far as the player wants. */
    fun play() = synchronized(lock) {
        paused = false
        limited = false
        lock.notifyAll()
    }

    /** Reads ahead within the budget only. */
    fun preload() {
        val stop = synchronized(lock) {
            val open = !limited
            limited = true
            paused = false
            lock.notifyAll()
            open
        }
        if (stop) interrupt {}
    }

    fun cancel() = interrupt { cancelled = true }

    /** Asks for the size with a one-byte request. The caller has decided that this is allowed. */
    fun probe(): Long {
        if (size > 0) return size
        exchange(0, 0, null, {}) { learn(contentRange(it, 0).second) }
        return size
    }

    private fun learn(total: Long) {
        if (size == total) return
        val changed = size > 0
        size = total
        // Also drops what is on disk of a file that has been replaced.
        bind()
        if (changed) throw PlaybackFailure("changed")
        onSize(total)
    }

    /** First-to-last byte count and total size of a partial response starting at [start]. */
    private fun contentRange(response: Response, start: Long): Pair<Long, Long> {
        // A server without ranges cannot be played online.
        if (response.code != 206) throw PlaybackFailure("range", response.code)
        val match = Regex("bytes (\\d{1,18})-(\\d{1,18})/(\\d{1,18})")
            .matchEntire(response.headers("Content-Range").singleOrNull().orEmpty())
        val (first, last, total) = (match ?: throw PlaybackFailure("range", 206))
            .destructured.toList().map { it.toLong() }
        val length = last - first + 1
        if (first != start || length <= 0 || last >= total ||
            response.headers("Content-Encoding").any { !it.equals("identity", true) } ||
            response.body.contentLength().let { it >= 0 && it != length }
        ) throw PlaybackFailure("range", 206)
        return length to total
    }

    /**
     * Sends one ranged GET, following at most five redirects by hand. The
     * response is closed unless [keep] takes it.
     */
    private fun <T> exchange(
        start: Long, end: Long, keep: ((Call, Response) -> Unit)?, check: () -> Unit, use: (Response) -> T,
    ): T {
        var address = request.url
        for (hop in 0..MAX_REDIRECTS) {
            check()
            val uri = request.checkedUri(address)
            val headers = request.checkedHeaders(uri.host)
            // Both parsers must agree on the host that was just checked.
            val url = address.toHttpUrlOrNull()?.takeIf {
                it.isHttps && it.host.equals(uri.host, true) && it.username.isEmpty() && it.password.isEmpty()
            } ?: throw PlaybackFailure("policy")
            val builder = Request.Builder().url(url)
            headers.forEach { (name, value) -> builder.header(name, value) }
            builder.header("Range", "bytes=$start-$end").header("Accept-Encoding", "identity")
            val call = client.newCall(builder.build())
            synchronized(lock) {
                if (cancelled) throw PlaybackFailure("cancelled")
                active.add(call)
            }
            var kept = false
            try {
                check()
                val response = call.execute()
                try {
                    check()
                    if (response.code in 300..399) {
                        val location = response.header("Location")
                        if (location == null || hop == MAX_REDIRECTS) throw PlaybackFailure("policy", response.code)
                        address = try {
                            URI(address).resolve(location).toString()
                        } catch (_: IllegalArgumentException) {
                            throw PlaybackFailure("policy", response.code)
                        }
                    } else {
                        if (response.code !in 200..299) throw PlaybackFailure("http", response.code)
                        val result = use(response)
                        if (keep != null) {
                            keep(call, response)
                            kept = true
                        }
                        return result
                    }
                } finally {
                    if (!kept) response.close()
                }
            } finally {
                if (!kept) {
                    call.cancel()
                    synchronized(lock) { active.remove(call) }
                }
            }
        }
        throw PlaybackFailure("policy")
    }

    inner class Reader {
        @Volatile private var closed = false
        private var call: Call? = null
        private var response: Response? = null
        private var epoch = -1L
        private var rangeLeft = 0L
        private var cached: ByteArray? = null
        private var cursor = 0
        private var staged: ByteArray? = null
        private var filled = 0

        fun close() {
            closed = true
            synchronized(lock) { lock.notifyAll() }
            finish()
        }

        fun check() {
            if (closed || cancelled || Thread.currentThread().isInterrupted) throw PlaybackFailure("cancelled")
        }

        private fun finish() {
            cached = null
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

        private inline fun <T> running(action: () -> T): T {
            while (true) {
                val now = synchronized(lock) {
                    while (paused && !closed && !cancelled) lock.wait()
                    generation
                }
                check()
                if (epoch != now) {
                    finish()
                    epoch = now
                }
                try {
                    val result = action()
                    check()
                    if (generation == now) return result
                } catch (e: IOException) {
                    check()
                    if (generation == now) throw e
                }
                finish()
            }
        }

        fun open(offset: Long): Long = running {
            position = offset
            if (size == 0L) {
                // Only the first block: the rest may be on disk under this size.
                request(offset, PlaybackCache.BLOCK.toLong())
            }
            size
        }

        /** Bytes the next request may ask for. Waits when the read-ahead budget is spent. */
        private fun allowance(wanted: Long): Long {
            var told = false
            while (true) {
                synchronized(lock) {
                    if (epoch != generation) throw IOException()
                    if (!limited) return if (economical) minOf(wanted, METERED_REQUEST) else wanted
                    val left = PRELOAD - preloaded
                    if (left > 0) return minOf(wanted, left, PlaybackCache.BLOCK.toLong())
                    if (told) lock.wait()
                }
                check()
                if (!told) onStarved()
                told = true
            }
        }

        private fun request(offset: Long, wanted: Long) {
            // First, because it also decides whether the request has to be small.
            admit()
            val length = allowance(wanted)
            rangeLeft = exchange(offset, offset + (length - 1), { c, r ->
                call = c
                response = r
            }, {
                check()
                if (epoch != generation) throw IOException()
                admit()
            }) { r ->
                val (got, total) = contentRange(r, offset)
                if (got > length) throw PlaybackFailure("range", 206)
                learn(total)
                got
            }
        }

        fun read(buffer: ByteArray, start: Int, length: Int, offset: Long, remaining: Long): Int = running {
            position = offset
            if (rangeLeft == 0L) {
                val slice = try {
                    disk?.lookup(offset, remaining)
                } catch (_: IOException) {
                    disk = null
                    null
                }
                cached = slice?.bytes
                cursor = 0
                if (cached != null) rangeLeft = slice!!.length else request(offset, slice?.length ?: remaining)
            }
            // Extractors stop at the last sample. Finish the file for the cache.
            if (cached == null && disk != null && rangeLeft < PlaybackCache.BLOCK && offset + rangeLeft == size) {
                val tail = ByteArray(rangeLeft.toInt())
                var used = 0
                while (used < tail.size) used += receive(tail, used, tail.size - used)
                stage(tail, 0, used, offset)
                finish()
                cached = tail
                cursor = 0
                rangeLeft = tail.size.toLong()
            }
            val count = minOf(length.toLong(), rangeLeft, remaining).toInt()
            cached?.let {
                it.copyInto(buffer, start, cursor, cursor + count)
                cursor += count
                rangeLeft -= count
                if (rangeLeft == 0L) cached = null
                return@running count
            }
            val n = receive(buffer, start, count)
            if (disk != null) stage(buffer, start, n, offset)
            rangeLeft -= n
            if (rangeLeft == 0L) finish()
            n
        }

        private fun receive(data: ByteArray, start: Int, length: Int): Int {
            check()
            if (epoch != generation) throw IOException()
            val n = (response ?: throw IOException()).body.source().read(data, start, length)
            if (n <= 0) throw IOException()
            synchronized(lock) {
                networkBytes += n
                if (limited) preloaded += n
            }
            return n
        }

        /** Publishes whole blocks; an interrupted one is dropped. */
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
                    }
                    staged = null
                    filled = 0
                }
            }
        }
    }
}

/** Media3 sees a constant address, never the platform's. */
internal class PreviewDataSource(private val stream: PreviewStream) : BaseDataSource(true) {
    private var reader: PreviewStream.Reader? = null
    private var uri: Uri? = null
    private var offset = 0L
    private var remaining = 0L

    // Neither an address nor a header may leave in an exception message.
    private inline fun <T> sanitized(block: () -> T): T = try {
        block()
    } catch (e: PlaybackFailure) {
        throw e
    } catch (e: DataSourceException) {
        throw e
    } catch (_: NativeMediaRequest.Rejected) {
        throw PlaybackFailure("policy")
    } catch (_: Exception) {
        throw PlaybackFailure("io")
    }

    override fun open(dataSpec: DataSpec): Long = sanitized {
        transferInitializing(dataSpec)
        val active = stream.Reader()
        reader = active
        val size = active.open(dataSpec.position)
        offset = dataSpec.position
        if (offset > size) throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        remaining = size - offset
        if (dataSpec.length != C.LENGTH_UNSET.toLong()) remaining = minOf(remaining, dataSpec.length)
        uri = dataSpec.uri
        transferStarted(dataSpec)
        remaining
    }

    override fun getUri() = uri

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int = sanitized {
        if (length == 0) return 0
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        val n = (reader ?: throw PlaybackFailure("cancelled")).read(buffer, offset, length, this.offset, remaining)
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
