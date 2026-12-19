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
import org.robolectric.shadows.ShadowNetwork

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CellularPlaybackTest {
    @get:Rule val folder = TemporaryFolder()
    private val cache by lazy { PlaybackCache(folder.newFolder()) }
    private val size = 14 * PlaybackCache.BLOCK + 453777
    private var version = 1
    private var meta = 0
    private var media = 0
    private val states = mutableListOf<String>()
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "fake"
        override suspend fun refreshAccessToken(failedToken: String) = error("unexpected")
    }
    private val client = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
        .addInterceptor { chain ->
            val req = chain.request()
            val result = Response.Builder().request(req).protocol(Protocol.HTTP_1_1).message("OK")
            if (req.header("Range") == null) {
                meta++
                result.code(200).body("""{"id":"test","appProperties":{"assetId":"x:p#1:main","kind":"media"},
                    "capabilities":{"canDownload":true},"size":"$size","version":"$version","mimeType":"video/mp4"}""".toResponseBody())
            } else {
                media++
                assertEquals("bytes=0-${size - 1}", req.header("Range"))
                result.code(206).header("Content-Range", "bytes 0-${size - 1}/$size")
                    .body(ByteArray(size) { it.toByte() }.toResponseBody())
            }
            result.build()
        }.build()

    private fun stream(only: Boolean = false) = DriveStream("x:p#1:main", "test", tokens, client, {},
        cache = cache.session("alice", "test"), cacheOnly = only,
        onCache = { state, n -> states.add("$state $n") })

    private fun play(s: DriveStream, start: Int = 0, end: Int = size) {
        val ds = DriveDataSource(s)
        val data = ByteArray(end - start)
        try {
            ds.open(DataSpec.Builder().setUri("playback:///clip.mp4").setPosition(start.toLong()).build())
            var used = 0
            while (used < data.size) {
                val n = ds.read(data, used, minOf(8192, data.size - used))
                assertTrue(n > 0)
                used += n
            }
            assertArrayEquals(ByteArray(data.size) { (start + it).toByte() }, data)
        } finally {
            ds.close()
        }
    }

    @Test fun extractorStopsBeforeEofThenReplayAndReentryAreFullHits() {
        val s = stream()
        play(s, end = size - 37)
        assertEquals(size.toLong(), cache.size())
        assertTrue(cache.session("alice", "test").complete(null))
        play(s)
        play(stream())
        assertEquals(1, media)
        assertEquals(3, meta)
        assertEquals(listOf("miss 0", "hit $size", "hit $size"), states)
    }

    @Test fun consentIsBoundToOneSessionAccountMediaAndNetwork() {
        val mobile = ShadowNetwork.newInstance(1)
        val scope = PlaybackChannel.Scope(42, "a", "file", "alice", 7, mobile, true)
        fun check(id: Long = 42, asset: String = "a", file: String = "file", account: String = "alice",
                  epoch: Long = 7, network: android.net.Network? = mobile, accepted: Boolean = true,
                  cached: Boolean = false) =
            scope.validate(id, asset, file, account, epoch, network, accepted, cached)
        assertNull(check())
        assertNull(check(accepted = false, cached = true))
        assertEquals("wifi", check(accepted = false))
        assertEquals("wifi", check(network = null))
        assertEquals("wifi", check(network = ShadowNetwork.newInstance(2)))
        assertEquals("auth", check(account = "bob"))
        assertEquals("auth", check(epoch = 8))
        assertEquals("binding", check(id = 43))
        assertEquals("binding", check(asset = "b"))
        assertEquals("binding", check(file = "other"))
    }

    @Test fun cachedCellularReopensAndSeekUseOnlyOneMetadataRequest() {
        play(stream())
        val s = stream(true)
        play(s)
        play(s, start = size - 3)
        assertEquals(2, meta)
        assertEquals(1, media)
        assertFalse(cache.session("bob", "test").complete(null))
        assertFalse(cache.session("alice", "other").complete(null))
    }

    @Test fun partialRequiresConsentAndNeverFallsThroughToMedia() {
        play(stream(), end = PlaybackCache.BLOCK)
        assertFalse(cache.session("alice", "test").complete(size.toLong()))
        assertEquals("confirm", assertThrows(PlaybackFailure::class.java) { play(stream(true)) }.reason)
        assertEquals(1, media)
    }

    @Test fun changedRevisionOrClearAfterPreflightCannotStartMedia() {
        play(stream())
        assertTrue(cache.session("alice", "test").complete(null))
        version++
        assertEquals("confirm", assertThrows(PlaybackFailure::class.java) { play(stream(true)) }.reason)
        assertEquals(0L, cache.size())
        play(stream())
        val s = stream(true)
        cache.clear()
        assertEquals("confirm", assertThrows(PlaybackFailure::class.java) { play(s) }.reason)
        assertEquals(2, media)
    }
}
