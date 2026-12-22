package com.james.easysave.playback

import androidx.media3.datasource.DataSpec
import com.james.easysave.NativeMediaRequest
import okhttp3.CookieJar
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.io.IOException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit

/** Build 195: anonymous reads of a platform video. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PreviewStreamTest {
    @get:Rule val folder = TemporaryFolder()
    private val requests = CopyOnWriteArrayList<Request>()
    private val redirects = HashMap<String, String>()
    private var size = 5 * 1024 * 1024 + 19
    private var ranged = true
    private var salt = 0

    private val server = Interceptor { chain ->
        val request = chain.request()
        requests += request
        val result = Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("OK")
        val target = redirects[request.url.toString()]
        val (first, last) = request.header("Range")!!.removePrefix("bytes=").split("-").map { it.toInt() }
        when {
            target != null -> result.code(302).header("Location", target).body("".toResponseBody())
            !ranged -> result.code(200).body(ByteArray(64).toResponseBody())
            else -> {
                val end = minOf(last, size - 1)
                val data = ByteArray(end - first + 1) { (first + it + salt).toByte() }
                result.code(206).header("Content-Range", "bytes $first-$end/$size").body(data.toResponseBody())
            }
        }.build()
    }
    private val client = PreviewStream.client().newBuilder().addInterceptor(server).build()

    private fun request(
        url: String = "https://video.example/a.mp4?token=secret",
        headers: Map<String, String> = mapOf("Referer" to "https://site.example/", "User-Agent" to "UA"),
    ) = NativeMediaRequest(mapOf(
        "url" to url, "headers" to headers,
        "mediaHosts" to listOf(mapOf("domain" to "video.example", "includeSubdomains" to true)),
    ), "videoUrl") { _, _, _, _ -> }

    private fun stream(
        request: NativeMediaRequest = request(), cache: PlaybackCache.Session? = null,
        known: Long = 0, starved: () -> Unit = {}, admit: () -> Unit = {},
    ) = PreviewStream(request, client, cache, admit, known, starved)

    private fun spec(start: Int, length: Int) = DataSpec.Builder().setUri("preview:///clip.mp4")
        .setPosition(start.toLong()).setLength(length.toLong()).build()

    private fun read(stream: PreviewStream, start: Int = 0, length: Int = size - start): Int {
        val source = PreviewDataSource(stream)
        val buffer = ByteArray(65536)
        var total = 0
        try {
            source.open(spec(start, length))
            while (true) {
                val n = source.read(buffer, 0, buffer.size)
                if (n == -1) return total
                assertEquals((start + total + salt).toByte(), buffer[0])
                total += n
            }
        } finally {
            source.close()
        }
    }

    private fun failure(stream: PreviewStream): PlaybackFailure = try {
        read(stream)
        throw AssertionError("must fail")
    } catch (e: IOException) {
        e as PlaybackFailure
    }

    private fun ranges() = requests.map { it.header("Range") }

    @Test fun theClientNeitherFollowsRedirectsNorKeepsCookiesAndTimesOut() {
        val http = PreviewStream.client()
        assertFalse(http.followRedirects)
        assertFalse(http.followSslRedirects)
        assertSame(CookieJar.NO_COOKIES, http.cookieJar)
        assertEquals(8000, http.connectTimeoutMillis)
        assertEquals(12000, http.readTimeoutMillis)
        assertThrows(IllegalArgumentException::class.java) {
            PreviewStream(request(), OkHttpClient(), null, {})
        }
    }

    @Test fun onlyDeclaredHeadersAreSentAndNeverACookie() {
        read(stream().apply { play() }, 0, 100)
        val headers = requests.single().headers
        assertEquals(setOf("Referer", "User-Agent", "Range", "Accept-Encoding"), headers.names())
        assertEquals("identity", headers["Accept-Encoding"])
        requests.clear()
        val bad = failure(stream(request(headers = mapOf("Cookie" to "a=b"))).apply { play() })
        assertEquals("policy", bad.reason)
        assertTrue(requests.isEmpty())
    }

    @Test fun everyRedirectIsCheckedAgain() {
        redirects["https://video.example/a.mp4?token=secret"] = "https://cdn.video.example/b.mp4"
        assertEquals(100, read(stream().apply { play() }, 0, 100))
        assertEquals(listOf("video.example", "cdn.video.example"), requests.map { it.url.host })
        assertEquals("https://site.example/", requests.last().header("Referer"))
        for (target in listOf("https://evil.example/a.mp4", "http://video.example/a.mp4",
            "https://video.example@evil.example/a", "https://user@video.example/a")) {
            requests.clear()
            redirects["https://video.example/a.mp4?token=secret"] = target
            val error = failure(stream().apply { play() })
            assertEquals("policy", error.reason)
            assertFalse(error.toString().contains("example"))
            assertEquals(1, requests.size)
        }
    }

    @Test fun atMostFiveRedirects() {
        redirects["https://video.example/a.mp4?token=secret"] = "https://video.example/1"
        for (i in 1..4) redirects["https://video.example/$i"] = "https://video.example/${i + 1}"
        read(stream().apply { play() }, 0, 10)
        assertEquals(6, requests.size)
        requests.clear()
        redirects["https://video.example/5"] = "https://video.example/6"
        assertEquals("policy", failure(stream().apply { play() }).reason)
        assertEquals(6, requests.size)
    }

    @Test fun oneConnectionReadsTheFileAndASeekStartsAtItsByte() {
        val stream = stream().apply { play() }
        assertEquals(size, read(stream))
        // The first block tells the size, the second request reads the rest.
        assertTrue(requests.size <= 2)
        requests.clear()
        read(stream, 4000003, 64)
        assertEquals(listOf("bytes=4000003-4000066"), ranges())
    }

    @Test fun aServerWithoutRangesIsNotStreamed() {
        ranged = false
        assertEquals("range", failure(stream().apply { play() }).reason)
    }

    @Test fun nothingIsRequestedWithoutConsent() {
        val stream = stream(admit = { throw PlaybackFailure("metered") }).apply { play() }
        assertEquals("metered", failure(stream).reason)
        assertTrue(requests.isEmpty())
    }

    @Test fun theQuestionCostsOneByte() {
        val stream = stream(admit = { throw PlaybackFailure("metered") })
        assertEquals(size.toLong(), stream.probe())
        assertEquals(listOf("bytes=0-0"), ranges())
    }

    @Test fun readingAheadStopsAtTwoMegabytesUntilPlay() {
        val starved = CopyOnWriteArrayList<Int>()
        val stream = stream(starved = { starved += 1 })
        val done = FutureTask { read(stream) }
        val loader = Thread(done).apply { start() }
        try {
            val end = System.currentTimeMillis() + 10000
            while (starved.isEmpty() && System.currentTimeMillis() < end) Thread.sleep(5)
            loader.join(200)
            assertFalse(done.isDone)
            assertEquals(1, starved.size)
            assertEquals(PreviewStream.PRELOAD, stream.networkBytes)
            // Not even more was asked for.
            assertEquals(PreviewStream.PRELOAD, requests.sumOf { r ->
                r.header("Range")!!.removePrefix("bytes=").split("-").map { it.toLong() }.let { it[1] - it[0] + 1 }
            })
            stream.play()
            assertEquals(size, done.get(10, TimeUnit.SECONDS))
        } finally {
            stream.cancel()
            loader.join(5000)
        }
    }

    @Test fun pauseStopsTheNetworkAndCancelEndsTheLoader() {
        val stream = stream().apply { play() }
        val source = PreviewDataSource(stream)
        source.open(spec(0, size))
        val data = ByteArray(16)
        assertEquals(16, source.read(data, 0, 16))
        stream.pause()
        val next = FutureTask { source.read(data, 0, 16) }
        val loader = Thread(next).apply { start() }
        loader.join(150)
        assertFalse(next.isDone)
        assertEquals(1, requests.size)
        stream.play()
        assertEquals(16, next.get(5, TimeUnit.SECONDS))
        assertEquals(16.toByte(), data[0])
        stream.pause()
        val last = FutureTask { runCatching { source.read(data, 0, 16) }.exceptionOrNull() }
        val waiting = Thread(last).apply { start() }
        stream.cancel()
        assertEquals("cancelled", (last.get(5, TimeUnit.SECONDS) as PlaybackFailure).reason)
        waiting.join(5000)
        source.close()
    }

    @Test fun aCachedVideoNeedsNoNetworkWhateverItsAddress() {
        val cache = PlaybackCache(File(folder.root, "video_preview"))
        fun session(key: String = "x|1|0") = cache.session("preview", key)
        read(stream(cache = session()).apply { play() }, 0, PlaybackCache.BLOCK)
        assertEquals(PlaybackCache.BLOCK.toLong() to null, session().coverage())
        read(stream(cache = session()).apply { play() })
        val (received, whole) = session().coverage()
        assertEquals(size.toLong(), received)
        assertEquals(size.toLong(), whole)
        assertTrue(session().complete(whole))

        requests.clear()
        val offline = stream(request("https://video.example/other?sig=new"), session(), known = whole!!,
            admit = { throw PlaybackFailure("metered") }).apply { play() }
        assertEquals(size, read(offline))
        assertTrue(requests.isEmpty())
        // Another item of the post, and the same id on another platform.
        assertEquals(0L to null, session("x|1|1").coverage())
        assertEquals(0L to null, session("instagram|1|0").coverage())
        assertTrue(folder.root.walk().none { "secret" in it.name || "|" in it.name || "example" in it.name })
    }

    @Test fun aReplacedFileIsNeverMixedWithTheOldOne() {
        val cache = PlaybackCache(File(folder.root, "video_preview"))
        fun session() = cache.session("preview", "x|1|0")
        read(stream(cache = session()).apply { play() })
        size -= 1000
        salt = 7
        assertEquals(size, read(stream(cache = session()).apply { play() }))
        assertEquals(size.toLong(), session().coverage().second)
    }

    @Test fun thePreviewCacheIsBoundedAndApartFromDrive() {
        val drive = PlaybackCache(File(folder.root, "video_playback"))
        val previews = PlaybackCache(File(folder.root, "video_preview"), limit = 2L * PlaybackCache.BLOCK)
        read(stream(cache = previews.session("preview", "x|1|0")).apply { play() })
        assertTrue(previews.size() <= 2L * PlaybackCache.BLOCK)
        assertEquals(0L, drive.size())
        val before = previews.size()
        assertTrue(drive.clear())
        assertEquals(before, previews.size())
    }

    @Test fun consentIsAskedForEachMeteredNetworkUnlessTheFileIsThere() {
        assertFalse(previewNeedsConsent(null, null, 0, null))
        assertTrue(previewNeedsConsent("101", null, 0, null))
        assertTrue(previewNeedsConsent("101", null, 50, 100))
        assertTrue(previewNeedsConsent("102", "101", 50, 100))
        assertFalse(previewNeedsConsent("101", "101", 50, 100))
        assertFalse(previewNeedsConsent("101", null, 100, 100))
    }
}
