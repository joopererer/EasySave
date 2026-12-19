package com.james.easysave.playback

import androidx.media3.datasource.DataSpec
import com.james.easysave.drive.DriveTokenProvider
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveStreamingTest {
    private val size = 10 * 1024 * 1024
    private val requests = CopyOnWriteArrayList<String>()
    private val client = OkHttpClient.Builder().followRedirects(false).retryOnConnectionFailure(false)
        .addInterceptor { chain ->
            val request = chain.request()
            val range = request.header("Range")
            requests.add(range ?: "meta")
            val result = Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("OK")
            if (range == null) {
                val json = """{"id":"test","appProperties":{"assetId":"x:p#1:main","kind":"media"},
                    "capabilities":{"canDownload":true},"size":"$size","version":"1","mimeType":"video/mp4"}"""
                result.code(200).body(json.toResponseBody())
            } else {
                val (first, last) = range.removePrefix("bytes=").split("-").map { it.toInt() }
                val data = ByteArray(last - first + 1) { (first + it).toByte() }
                result.code(206).header("Content-Range", "bytes $first-$last/$size")
                    .header("Content-Length", data.size.toString()).body(data.toResponseBody())
            }
            result.build()
        }.build()
    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "fake"
        override suspend fun refreshAccessToken(failedToken: String) = error("unexpected")
    }
    private val stream = DriveStream("x:p#1:main", "test", tokens, client, {})
    private val ds = DriveDataSource(stream)

    private fun spec(position: Long = 0, length: Long = -1) =
        DataSpec.Builder().setUri("playback:///clip.mp4").setPosition(position).setLength(length).build()

    @Test fun tenMiBSequentialUsesOneMetadataAndOneMediaRequest() {
        assertEquals(size.toLong(), ds.open(spec()))
        val buffer = ByteArray(65536)
        var total = 0
        while (true) {
            val n = ds.read(buffer, 0, buffer.size)
            if (n == -1) break
            assertEquals(total.toByte(), buffer[0])
            total += n
        }
        assertEquals(size, total)
        assertEquals(listOf("meta", "bytes=0-${size - 1}"), requests)
        ds.close()
    }

    @Test fun reopenAfterSeekChecksMetadataThenReadsExactOffset() {
        for (start in listOf(0L, 8000003L, 37L)) {
            ds.open(spec(start, 256))
            val data = ByteArray(4)
            assertEquals(4, ds.read(data, 0, 4))
            assertEquals(start.toByte(), data[0])
            ds.close()
        }
        assertEquals(listOf("meta", "bytes=0-255", "meta", "bytes=8000003-8000258",
            "meta", "bytes=37-292"), requests)
    }

    @Test fun pauseStopsInflightMediaAndResumeUsesNextUnreadByte() {
        ds.open(spec(67, 1024))
        val data = ByteArray(16)
        assertEquals(16, ds.read(data, 0, 16))
        stream.pause()
        val entered = CountDownLatch(1)
        val pending = FutureTask {
            entered.countDown()
            ds.read(data, 0, 16)
        }
        val worker = Thread(pending)
        worker.start()
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            worker.join(150)
            assertFalse(pending.isDone)
            assertEquals(listOf("meta", "bytes=67-1090"), requests)
            stream.resume()
            assertEquals(16, pending.get(5, TimeUnit.SECONDS))
            assertEquals(83.toByte(), data[0])
            assertEquals(listOf("meta", "bytes=67-1090", "meta", "bytes=83-1090"), requests)
        } finally {
            stream.cancel()
            worker.join(5000)
            ds.close()
        }
    }
}
