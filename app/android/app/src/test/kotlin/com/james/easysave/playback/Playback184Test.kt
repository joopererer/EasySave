package com.james.easysave.playback

import androidx.media3.datasource.DataSpec
import com.james.easysave.drive.DriveTokenProvider
import okhttp3.*
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import okio.Buffer
import okio.ForwardingSource
import okio.buffer
import okhttp3.ResponseBody.Companion.asResponseBody

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Playback184Test {
    private var bytes: MediaRead? = null
    private var mediaCall: Call? = null
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "fake"
        override suspend fun refreshAccessToken(failedToken: String) = error("unexpected")
    }
    private var matches = """[{"id":"movie"}]"""
    private var role = "live_video"
    private val client = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
        .addInterceptor { chain ->
            val req = chain.request()
            val r = Response.Builder().request(req).protocol(Protocol.HTTP_1_1).message("OK")
            when {
                req.url.queryParameter("q") != null -> {
                    assertTrue(req.url.queryParameter("q")!!.contains("x:p#1:live_video"))
                    r.code(200).body("""{"files":$matches}""".toResponseBody())
                }
                req.header("Range") == null -> {
                    assertEquals("movie", req.url.pathSegments.last())
                    r.code(200).body("""{"id":"movie","appProperties":{"assetId":"x:p#1:$role","kind":"media","role":"$role"},
                        "capabilities":{"canDownload":true},"size":"65536","version":"1","mimeType":"video/mp4",
                        "videoMediaMetadata":{"durationMillis":"18500"}}""".toResponseBody())
                }
                else -> {
                    mediaCall = chain.call()
                    bytes = req.tag(MediaRead::class.java)
                    r.code(206).header("Content-Range", "bytes 0-65535/65536")
                        .body(ByteArray(65536).toResponseBody())
                }
            }
            r.build()
        }.build()

    @Test fun trimLevels() {
        for (level in listOf(0, 5, 10)) assertFalse(releaseForTrim(level))
        for (level in listOf(15, 20, 40, 60, 80)) assertTrue(releaseForTrim(level))
    }

    @Test fun releaseCancelsActiveCallAndFreezesReadCounter() {
        val stream = DriveStream("x:p#1:live_video", "", tokens, client, {})
        val ds = DriveDataSource(stream)
        ds.open(DataSpec.Builder().setUri("playback:///clip.mp4").build())
        val data = ByteArray(1024)
        assertEquals(1024, ds.read(data, 0, data.size))
        val before = bytes!!.bytes.get()
        var snapshot = -1L
        assertEquals(1024L, stream.cancel { id, n ->
            assertEquals(bytes!!.id, id)
            snapshot = n
        })
        assertTrue(mediaCall!!.isCanceled())
        assertEquals(before, snapshot)
        repeat(3) {
            assertEquals("cancelled", assertThrows(PlaybackFailure::class.java) {
                ds.read(data, 0, data.size)
            }.reason)
        }
        assertEquals(before, bytes!!.bytes.get())
        ds.close()
    }

    @Test fun blockedReadCannotPublishBytesThatArriveAfterRelease() {
        val entered = CountDownLatch(1)
        val unblock = CountDownLatch(1)
        val slow = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
            .addInterceptor { chain ->
                val response = chain.proceed(chain.request())
                if (chain.request().header("Range") == null) return@addInterceptor response
                val source = object : ForwardingSource(response.body.source()) {
                    override fun read(sink: Buffer, byteCount: Long): Long {
                        entered.countDown()
                        check(unblock.await(5, TimeUnit.SECONDS))
                        return super.read(sink, byteCount)
                    }
                }
                response.newBuilder().body(source.buffer().asResponseBody(null, 65536)).build()
            }.addInterceptor(client.interceptors.first()).build()
        val stream = DriveStream("x:p#1:live_video", "movie", tokens, slow, {})
        val ds = DriveDataSource(stream)
        ds.open(DataSpec.Builder().setUri("playback:///clip.mp4").build())
        val task = FutureTask {
            assertThrows(PlaybackFailure::class.java) { ds.read(ByteArray(16), 0, 16) }.reason
        }
        Thread(task).start()
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            assertEquals(0L, stream.cancel())
            assertTrue(mediaCall!!.isCanceled())
        } finally {
            unblock.countDown()
        }
        assertEquals("cancelled", task.get(5, TimeUnit.SECONDS))
        assertEquals(0L, bytes!!.bytes.get())
        ds.close()
    }

    @Test fun missingOrAmbiguousMotionNeverDownloads() {
        for (list in listOf("[]", """[{"id":"a"},{"id":"b"}]""")) {
            matches = list
            val stream = DriveStream("x:p#1:live_video", "", tokens, client, {})
            assertEquals("binding", assertThrows(PlaybackFailure::class.java) { stream.Reader().open() }.reason)
            assertNull(mediaCall)
        }
    }

    @Test fun mainCannotSubstituteForLiveVideo() {
        role = "main"
        val stream = DriveStream("x:p#1:live_video", "movie", tokens, client, {})
        assertEquals("binding", assertThrows(PlaybackFailure::class.java) { stream.Reader().open() }.reason)
        assertNull(mediaCall)
    }

    @Test fun durationReadsOnlyBoundMetadata() {
        role = "main"
        var duration = 0L
        DriveStream("x:p#1:main", "movie", tokens, client, {}, onDuration = { duration = it }).Reader().open()
        assertEquals(18500L, duration)
        assertNull(mediaCall)
    }
}
