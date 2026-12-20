package com.james.easysave.playback

import androidx.media3.datasource.DataSpec
import com.james.easysave.drive.DriveTokenProvider
import com.james.easysave.drive.CachedDriveTokenProvider
import com.james.easysave.drive.DriveTokenCache
import okhttp3.*
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveDataSourceTest {
    private val calls = mutableListOf<Request>()
    private var refreshes = 0
    private var version = 1
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "initial"
        override suspend fun refreshAccessToken(failedToken: String): String {
            refreshes++
            return "fresh"
        }
    }

    private fun source(
        provider: DriveTokenProvider = tokens,
        respond: Response.Builder.(Request) -> Unit,
    ): DriveDataSource {
        val client = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
            .addInterceptor { chain ->
                val request = chain.request()
                calls.add(request)
                Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("test")
                    .code(200).body("".toResponseBody())
                    .apply { respond(request) }.build()
            }.build()
        return DriveDataSource(DriveStream("x:p#1:main", "file", provider, client, {}))
    }

    private fun Response.Builder.meta() {
        body("""{"id":"file","appProperties":{"assetId":"x:p#1:main","kind":"media"},
            "capabilities":{"canDownload":true},"size":"4","version":"$version","mimeType":"video/mp4"}""".toResponseBody())
    }

    private fun Response.Builder.chunk(range: String = "bytes 1-3/4", data: String = "abc") {
        code(206).header("Content-Range", range).body(data.toResponseBody())
    }

    private val spec get() = DataSpec.Builder().setUri("playback:///clip.mp4").setPosition(1).build()

    @Test fun crossHostRedirectDropsIdentity() {
        val ds = source {
            if (it.url.host == "www.googleapis.com") {
                assertEquals("Bearer initial", it.header("Authorization"))
                if (it.header("Range") == null) meta()
                else code(302).header("Location", "https://a.googleusercontent.com/content")
            } else {
                assertNull(it.header("Authorization"))
                assertNull(it.header("Cookie"))
                assertEquals("bytes=1-3", it.header("Range"))
                chunk()
            }
        }
        assertEquals(3L, ds.open(spec))
        val data = ByteArray(3)
        assertEquals(3, ds.read(data, 0, 3))
        assertEquals("abc", String(data))
        assertEquals(-1, ds.read(data, 0, 3))
        ds.close()
    }

    @Test fun rejectsUnsafeRedirects() {
        for (location in listOf("http://a.googleusercontent.com", "https://www.googleapis.com/other",
            "https://a.googleusercontent.com.evil.test", "https://user@a.googleusercontent.com",
            "https://a.googleusercontent.com:444")) {
            calls.clear()
            val ds = source { code(302).header("Location", location) }
            assertEquals("redirect", assertThrows(PlaybackFailure::class.java) { ds.open(spec) }.reason)
            assertEquals(1, calls.size)
            ds.close()
        }
    }

    @Test fun unauthorizedRetriesOnlyOnce() {
        val ds = source { code(401) }
        assertEquals(401, assertThrows(PlaybackFailure::class.java) { ds.open(spec) }.status)
        assertEquals(1, refreshes)
        assertEquals(2, calls.size)
        assertEquals("Bearer fresh", calls.last().header("Authorization"))
        ds.close()
    }

    @Test fun range401RefreshesViaSharedProviderAndReplaysSameInterval() {
        val cleared = mutableListOf<String>()
        val provider = CachedDriveTokenProvider(
            cache = DriveTokenCache().apply { put("initial") },
            fetcher = { refreshes++; "fresh" },
            clearToken = { cleared.add(it) },
        )
        val ds = source(provider) {
            if (it.header("Range") == null) meta()
            else if (it.header("Authorization") == "Bearer initial") code(401)
            else chunk()
        }
        ds.open(spec)
        val data = ByteArray(3)
        assertEquals(3, ds.read(data, 0, 3))
        assertEquals("abc", String(data))
        assertEquals(listOf("initial"), cleared)
        assertEquals(1, refreshes)
        val ranges = calls.filter { it.header("Range") != null }
        assertEquals(listOf("bytes=1-3", "bytes=1-3"), ranges.map { it.header("Range") })
        assertEquals(listOf("Bearer initial", "Bearer fresh"), ranges.map { it.header("Authorization") })
        assertEquals("Bearer fresh", calls.last().header("Authorization"))
        ds.close()
    }

    @Test fun failedRefreshStopsWithoutAnotherRequest() {
        val provider = CachedDriveTokenProvider(
            cache = DriveTokenCache().apply { put("initial") },
            fetcher = { refreshes++; throw java.io.IOException() },
        )
        val ds = source(provider) { code(401) }
        val error = assertThrows(PlaybackFailure::class.java) { ds.open(spec) }
        assertEquals("auth", error.reason)
        assertEquals(401, error.status)
        assertEquals(1, refreshes)
        assertEquals(1, calls.size)
        ds.close()
    }

    @Test fun closeDuringReadStopsBeforeNextMetadataRequest() {
        lateinit var ds: DriveDataSource
        ds = source {
            if (it.header("Range") == null) meta() else {
                ds.close()
                chunk()
            }
        }
        ds.open(spec)
        val data = ByteArray(3)
        assertThrows(PlaybackFailure::class.java) { ds.read(data, 0, 3) }
        assertArrayEquals(ByteArray(3), data)
        assertEquals(2, calls.size)
        ds.close()
    }

    @Test fun badStatusRangeAndLengthNeverReachPlayer() {
        for (bad in listOf("200", "bytes 0-2/4", "bytes 1-3/5", "bytes 1-2/4", "short", "extra", "gzip")) {
            val ds = source {
                if (it.header("Range") == null) meta()
                else when (bad) {
                    "200" -> code(200)
                    "short" -> chunk(data = "ab")
                    "extra" -> chunk(data = "abcd")
                    "gzip" -> { chunk(); header("Content-Encoding", "gzip") }
                    else -> chunk(bad)
                }
            }
            ds.open(spec)
            assertEquals("range", assertThrows(PlaybackFailure::class.java) { ds.read(ByteArray(3), 0, 3) }.reason)
            ds.close()
        }
    }

    @Test fun sameSizeReplacementAndCancellation() {
        val ds = source {
            if (it.header("Range") == null) meta() else { chunk(); version++ }
        }
        ds.open(spec)
        val data = ByteArray(3)
        assertEquals(3, ds.read(data, 0, 3))
        ds.close()
        assertEquals("changed", assertThrows(PlaybackFailure::class.java) { ds.open(spec) }.reason)
        assertEquals(1, calls.count { it.header("Range") != null })
        ds.close()
        ds.close()
        val before = calls.size
        assertEquals("cancelled", assertThrows(PlaybackFailure::class.java) { ds.read(data, 0, 3) }.reason)
        assertEquals(before, calls.size)
    }
}
