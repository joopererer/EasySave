package com.james.easysave.playback

import androidx.media3.datasource.DataSpec
import com.james.easysave.drive.DriveTokenProvider
import okhttp3.*
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.atomic.AtomicLong

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PlaybackCacheTest {
    @get:Rule val folder = TemporaryFolder()
    private val dir by lazy { folder.newFolder() }
    private val cache by lazy { PlaybackCache(dir) }
    private val size = PlaybackCache.BLOCK * 2 + 19
    private var version = 1
    private var badRange = false
    private val requests = mutableListOf<String>()
    private val logs = mutableListOf<String>()
    private var counter: AtomicLong? = null
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "fake"
        override suspend fun refreshAccessToken(failedToken: String) = error("unexpected")
    }
    private val client = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
        .addInterceptor { chain ->
            val req = chain.request()
            val range = req.header("Range")
            requests += range ?: "meta"
            val result = Response.Builder().request(req).protocol(Protocol.HTTP_1_1).message("OK")
            if (range == null) {
                val json = """{"id":"test","appProperties":{"assetId":"x:p#1:main","kind":"media"},
                    "capabilities":{"canDownload":true},"size":"$size","version":"$version","mimeType":"video/mp4"}"""
                result.code(200).body(json.toResponseBody())
            } else {
                counter = req.tag(AtomicLong::class.java)
                val (first, last) = range.removePrefix("bytes=").split("-").map { it.toInt() }
                val data = ByteArray(last - first + 1) { (first + it + version).toByte() }
                result.code(206).header("Content-Range", if (badRange) "invalid" else "bytes $first-$last/$size")
                    .header("Content-Length", data.size.toString()).body(data.toResponseBody())
            }
            result.build()
        }.build()

    private fun stream(disk: PlaybackCache = cache, account: String = "alice") =
        DriveStream("x:p#1:main", "test", tokens, client, {}, cache = disk.session(account, "test"),
            onCache = { state, n -> logs += "$state $n" })

    private fun spec(start: Int, length: Int) = DataSpec.Builder().setUri("playback:///clip.mp4")
        .setPosition(start.toLong()).setLength(length.toLong()).build()

    private fun play(source: DriveStream = stream(), start: Int = 0, length: Int = size) {
        requests.clear()
        logs.clear()
        val ds = DriveDataSource(source)
        try {
            ds.open(spec(start, length))
            val data = ByteArray(length)
            var read = 0
            while (read < length) {
                val n = ds.read(data, read, minOf(23001, length - read))
                assertTrue(n > 0)
                read += n
            }
            assertArrayEquals(ByteArray(length) { (start + it + version).toByte() }, data)
        } finally {
            ds.close()
        }
    }

    @Test fun replayAndReentryOnlyRequestMetadata() {
        val s = stream()
        play(s)
        assertEquals(listOf("meta", "bytes=0-${size - 1}"), requests)
        assertEquals(listOf("miss 0"), logs)
        s.pause()
        s.resume()
        play(s)
        assertEquals(listOf("meta"), requests)
        assertEquals("hit $size", logs.last())
        play(stream(PlaybackCache(dir)))
        assertEquals(listOf("meta"), requests)
        play(start = 11, length = 57)
        assertEquals(listOf("meta"), requests)
    }

    @Test fun partialOnlyFetchesHoles() {
        play(start = 99, length = 101)
        play()
        assertEquals(listOf("meta", "bytes=0-98", "bytes=200-${size - 1}"), requests)
        assertTrue("partial 101" in logs)
        play()
        assertEquals(listOf("meta"), requests)
    }

    @Test fun revisionChangeStopsStreamAndInvalidatesSameSizeContent() {
        val source = stream()
        play(source)
        version++
        assertEquals("changed", assertThrows(PlaybackFailure::class.java) { play(source) }.reason)
        assertEquals(0L, cache.size())
        play()
        assertEquals(2, requests.size)
    }

    @Test fun accountAndFileIsolation() {
        play()
        play(stream(account = "bob"))
        assertEquals(2, requests.size)
        val other = cache.session("alice", "other")
        other.bind(Revision(1, size.toLong(), "", ""))
        assertNull(other.lookup(0, 3).bytes)
        assertEquals(2L * size, cache.size())
    }

    @Test fun leastRecentlyReadIsEvictedAtCapacity() {
        val events = mutableListOf<String>()
        val small = PlaybackCache(dir, 8) { events.add(it) }
        val s = small.session("alice", "test")
        s.bind(Revision(1, 12, "", ""))
        s.store(0, ByteArray(4))
        s.store(4, ByteArray(4))
        assertNotNull(s.lookup(0, 4).bytes)
        s.store(8, ByteArray(4))
        assertEquals(8L, small.size())
        assertNull(s.lookup(4, 4).bytes)
        assertNotNull(s.lookup(0, 4).bytes)
        assertNotNull(s.lookup(8, 4).bytes)
        assertEquals(listOf("evict bytes=4"), events)
    }

    @Test fun interruptedResponseCountsBytesAndKeepsOnlyFinishedBlocks() {
        val s = stream()
        val ds = DriveDataSource(s)
        ds.open(spec(0, size))
        val data = ByteArray(PlaybackCache.BLOCK + 13)
        var read = 0
        while (read < data.size) {
            val n = ds.read(data, read, data.size - read)
            assertTrue(n > 0)
            read += n
        }
        s.pause()
        s.cancel()
        ds.close()
        assertEquals(data.size.toLong(), counter!!.get())
        assertEquals(PlaybackCache.BLOCK.toLong(), cache.size())
        play()
        assertEquals(listOf("meta", "bytes=${PlaybackCache.BLOCK}-${size - 1}"), requests)
    }

    @Test fun clearRejectsLatePublicationAndInterruptedWrites() {
        val s = stream()
        play(s)
        assertTrue(cache.clear())
        play(s)
        assertEquals(0L, cache.size())
        dir.resolve("span123.tmp").writeBytes(ByteArray(9))
        assertEquals(0L, PlaybackCache(dir).size())
        assertTrue(dir.listFiles()!!.isEmpty())
    }

    @Test fun corruptSpanAndInvalidRangeAreNeverServed() {
        badRange = true
        assertThrows(PlaybackFailure::class.java) { play() }
        assertEquals(0L, cache.size())
        badRange = false
        play(length = 4)
        dir.listFiles()!!.single().writeBytes(ByteArray(4))
        play(length = 4)
        assertEquals(listOf("meta", "bytes=0-3"), requests)
    }

    @Test fun failedPurgeIsRetriedBeforeReopeningCache() {
        play()
        dir.resolve(".clearing").createNewFile()
        assertEquals(0L, PlaybackCache(dir).size())
        assertTrue(dir.listFiles()!!.isEmpty())
    }

    @Test fun unavailableDiskStillStreams() {
        val disk = PlaybackCache(folder.newFile())
        play(stream(disk))
        assertEquals(listOf("meta", "bytes=0-${size - 1}"), requests)
    }
}
