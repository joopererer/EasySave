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
class Playback185Test {
    @get:Rule val folder = TemporaryFolder()
    private val root by lazy { folder.newFolder() }
    private var cache = lazy { PlaybackCache(root) }
    private var version = 9
    private var head = "first"
    private var checksum = "a".repeat(32)
    private var asset = "x:p#1:main"
    private var metadata = 0
    private var media = 0
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "fake"
        override suspend fun refreshAccessToken(failedToken: String) = error("unexpected")
    }
    private val client = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
        .addInterceptor { chain ->
            val req = chain.request()
            val response = Response.Builder().request(req).protocol(Protocol.HTTP_1_1).message("OK")
            if (req.header("Range") == null) {
                metadata++
                response.code(200).body("""{"id":"test","capabilities":{"canDownload":true},
                    "appProperties":{"assetId":"$asset","kind":"media","tags":"edit$version"},
                    "description":"edit$version","size":"4","version":"$version","mimeType":"video/mp4",
                    "md5Checksum":"$checksum","headRevisionId":"$head"}""".toResponseBody())
            } else {
                media++
                response.code(206).header("Content-Range", "bytes 0-3/4")
                    .body(ByteArray(4) { media.toByte() }.toResponseBody())
            }.build()
        }.build()

    private fun session() = cache.value.session("account", "test")
    private fun stream(only: Boolean = false) = DriveStream(asset, "test", tokens, client, {},
        cache = session(), cacheOnly = only)

    private fun read(stream: DriveStream, expected: Byte = 1) {
        val ds = DriveDataSource(stream)
        try {
            ds.open(DataSpec.Builder().setUri("playback:///clip.mp4").build())
            val data = ByteArray(4)
            assertEquals(4, ds.read(data, 0, 4))
            assertArrayEquals(ByteArray(4) { expected }, data)
        } finally {
            ds.close()
        }
    }

    private fun metadataEdit() {
        val ongoing = stream()
        read(ongoing)
        version++
        read(ongoing)
        cache = lazy { PlaybackCache(root) }
        assertTrue(session().complete(null))
        head = "another"
        version++
        read(stream(only = true))
        assertEquals(3, metadata)
        assertEquals(1, media)
        assertTrue(session().complete(null))
    }

    @Test fun ordinaryMetadataEditKeepsOpenStreamAndCellularHit() = metadataEdit()

    @Test fun legacySpansAreDroppedBeforeCellularPreflight() {
        root.resolve("old.version.0.end.digest").writeBytes(ByteArray(4))
        assertEquals(0L, cache.value.size())
        assertTrue(root.listFiles()!!.isEmpty())
    }

    @Test fun liveMetadataEditKeepsOpenStreamAndCellularHit() {
        asset = "x:p#1:live_video"
        metadataEdit()
    }

    @Test fun sameSizeReplacementNeverUsesStaleBytesOrUnauthorizedMedia() {
        asset = "x:p#1:live_video"
        read(stream())
        assertTrue(session().complete(4))
        checksum = "b".repeat(32)
        assertEquals("confirm", assertThrows(PlaybackFailure::class.java) { read(stream(true)) }.reason)
        assertFalse(session().complete(4))
        assertEquals(1, media)
        read(stream(), 2)
        assertEquals(2, media)
    }

    @Test fun missingChecksumUsesHeadAndStopsOnReplacement() {
        checksum = ""
        val ongoing = stream()
        read(ongoing)
        version++
        read(ongoing)
        head = "replacement"
        assertEquals("changed", assertThrows(PlaybackFailure::class.java) { read(ongoing) }.reason)
        assertFalse(session().complete(null))
        assertEquals(1, media)
    }

    @Test fun changingRouteOrHoldingAgainRequiresNewPreflight() {
        val scope = PlaybackChannel.Scope(1, asset, "test", "account", 1, ShadowNetwork.newInstance(1), true)
        val next = scope.copy(id = 2)
        assertTrue(next.retryAfterGap(scope))
        assertFalse(next.copy(network = ShadowNetwork.newInstance(2)).retryAfterGap(scope))
        assertFalse(next.copy(account = "other").retryAfterGap(scope))
        val live = scope.copy(asset = "x:p#1:live_video")
        assertFalse(live.copy(id = 2).retryAfterGap(live))
    }
}
