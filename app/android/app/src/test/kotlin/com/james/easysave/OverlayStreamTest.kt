package com.james.easysave

import android.app.Activity
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.widget.TextView
import androidx.media3.exoplayer.ExoPlayer
import com.james.easysave.playback.PlaybackCache
import com.james.easysave.playback.PreviewStream
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.asResponseBody
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import okio.Source
import okio.Timeout
import okio.buffer
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowNetworkCapabilities
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.time.Duration
import java.util.concurrent.CopyOnWriteArrayList

/** Build 196: the overlay plays online, and asks with one finger on mobile data. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w360dp-h640dp-xxhdpi")
class OverlayStreamTest {
    private lateinit var activity: Activity
    private lateinit var panel: SelectPanelView
    private val ranges = CopyOnWriteArrayList<LongRange>()
    private val cookies = CopyOnWriteArrayList<String?>()
    /** One minute of silence. Only its header exists: whole copies would fill the heap of the suite. */
    private val header = wavHeader(60)
    private val total = 44 + 44100 * 4 * 60
    /** Set to break the connection after this many bytes of a response. */
    @Volatile private var cut = Int.MAX_VALUE
    private val client = PreviewStream.client().newBuilder().addInterceptor { chain ->
        val (first, last) = chain.request().header("Range")!!.removePrefix("bytes=").split("-").map { it.toInt() }
        val end = minOf(last, total - 1)
        ranges += first.toLong()..end.toLong()
        cookies += chain.request().header("Cookie")
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("OK").code(206)
            .header("Content-Range", "bytes $first-$end/$total")
            .body(if (end - first < cut) body(first, end - first + 1).asResponseBody(null, end - first + 1L)
                else body(first, cut).asResponseBody(null, -1)).build()
    }.build()

    private fun body(start: Int, length: Int) = object : Source {
        private var at = start
        private val end = start + length
        override fun read(sink: Buffer, byteCount: Long): Long {
            if (at == end) return -1
            val n = minOf(byteCount, (end - at).toLong(), 8192L).toInt()
            sink.write(ByteArray(n) { if (at + it < 44) header[at + it] else 0 })
            at += n
            return n.toLong()
        }
        override fun timeout() = Timeout.NONE
        override fun close() = Unit
    }.buffer()

    private fun wavHeader(seconds: Int): ByteArray {
        val data = 44100 * 4 * seconds
        return ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            .put("RIFF".toByteArray()).putInt(36 + data).put("WAVEfmt ".toByteArray()).putInt(16)
            .putShort(1).putShort(2).putInt(44100).putInt(44100 * 4).putShort(4).putShort(16)
            .put("data".toByteArray()).putInt(data).array()
    }

    private fun network(free: Boolean) {
        val manager = activity.getSystemService(ConnectivityManager::class.java)
        val capabilities = ShadowNetworkCapabilities.newInstance()
        shadowOf(capabilities).apply {
            addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            if (free) addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            else removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        }
        shadowOf(manager).setNetworkCapabilities(manager.activeNetwork, capabilities)
    }

    private fun field(name: String): Any? = SelectPanelView::class.java.getDeclaredField(name)
        .apply { isAccessible = true }.get(panel)
    private val overlay get() = field("previewOverlay") as View
    private val prompt get() = field("previewFailure") as TextView
    private val player get() = field("mediaPlayer") as ExoPlayer?
    private fun loaded() = ranges.sumOf { it.last - it.first + 1 }

    private fun step() {
        // Also moves the clock of the player's own thread.
        ShadowLooper.shadowMainLooper().idleFor(Duration.ofMillis(5))
        Thread.sleep(5)
    }

    private fun until(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 10000
        while (!condition()) {
            assertTrue("$what: ${ranges.size} requests, ${loaded()} bytes", System.currentTimeMillis() < end)
            step()
        }
    }

    /** For what must not happen: nothing reports a request that is not sent. */
    private fun rest(millis: Long = 300) {
        val end = System.currentTimeMillis() + millis
        while (System.currentTimeMillis() < end) step()
    }

    private fun touch(action: Int, x: Float, y: Float) {
        val now = SystemClock.uptimeMillis()
        panel.dispatchTouchEvent(MotionEvent.obtain(now, now, action, x, y, 0))
    }

    private fun peek(index: Int = 0) = SelectPanelView::class.java
        .getDeclaredMethod("showPreview", Int::class.javaPrimitiveType)
        .apply { isAccessible = true }.invoke(panel, index)

    private fun question() {
        until("question") { field("meteredPrompt") != null }
        step()
    }

    private fun confirm() {
        val x = prompt.x + prompt.width / 2
        val y = prompt.y + prompt.height / 2
        touch(MotionEvent.ACTION_MOVE, x, y)
        touch(MotionEvent.ACTION_UP, x, y)
    }

    @Before fun start() {
        activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        PreviewPool.init(activity.application)
        panel = SelectPanelView(activity) {}
        panel.previewHttp = client
        activity.setContentView(panel)
        val image = mapOf("url" to "https://image.example/a.jpg", "mediaHosts" to emptyList<Any>())
        panel.setItems(List(2) {
            mapOf("thumbRequest" to image, "imageRequest" to image, "video" to true, "videoRequest" to mapOf(
                "url" to "https://video.example/$it", "headers" to emptyMap<String, String>(),
                "mediaHosts" to listOf(mapOf("domain" to "video.example")), "streamKey" to "x|1|$it",
            ))
        })
        step()
    }

    @After fun stop() {
        panel.release()
        PlaybackCache.previews(activity).clear()
    }

    @Test fun onWifiAPeekPlaysOnlineAndEndsWithTheFinger() {
        network(free = true)
        peek()
        until("player") { player != null && loaded() > 0 }
        assertNull(field("meteredPrompt"))
        assertEquals(false, field("pinnedPreview"))
        assertTrue(cookies.all { it == null })
        touch(MotionEvent.ACTION_UP, 5f, 5f)
        assertEquals(View.GONE, overlay.visibility)
        assertNull(player)
        rest()
        val before = ranges.size
        rest()
        assertEquals(before, ranges.size)
    }

    @Test fun lettingGoElsewhereCancelsWithoutLoading() {
        network(free = false)
        peek()
        question()
        assertTrue(prompt.text.contains("仅本次播放"))
        // One byte named the size.
        assertEquals(listOf(0L..0L), ranges.toList())
        touch(MotionEvent.ACTION_MOVE, 5f, 5f)
        touch(MotionEvent.ACTION_UP, 5f, 5f)
        assertEquals(View.GONE, overlay.visibility)
        assertNull(field("meteredPrompt"))
        rest()
        assertEquals(1, ranges.size)
        assertNull(player)
    }

    @Test fun slidingOntoTheButtonConfirmsAndPins() {
        network(free = false)
        peek()
        question()
        confirm()
        assertEquals(true, field("pinnedPreview"))
        assertEquals(View.VISIBLE, overlay.visibility)
        assertEquals(View.VISIBLE, (field("previewCloseBtn") as View).visibility)
        until("loading") { player != null && loaded() > 1024 * 1024 }
        // Another touch does not end it; the close button does.
        touch(MotionEvent.ACTION_DOWN, 5f, 5f)
        touch(MotionEvent.ACTION_UP, 5f, 5f)
        assertEquals(View.VISIBLE, overlay.visibility)
        (field("previewCloseBtn") as View).performClick()
        assertEquals(View.GONE, overlay.visibility)
        assertEquals(false, field("pinnedPreview"))
        assertNull(player)
    }

    @Test fun aMeteredVideoIsLoadedFifteenSecondsAheadOnly() {
        network(free = false)
        peek()
        question()
        confirm()
        until("player") { player != null }
        // The test's sound card plays as fast as it is fed.
        player!!.pause()
        fun ahead() = player!!.totalBufferedDuration
        until("fifteen seconds") { ahead() >= 14_900 }
        rest(600)
        assertTrue("${ahead()}", ahead() < 16_000)
        val needed = (player!!.currentPosition + 16_000) * 44100 * 4 / 1000
        assertTrue("${loaded()} of $needed", loaded() <= needed + PreviewStream.METERED_REQUEST)
        assertTrue(loaded() < total)
        assertTrue(ranges.all { it.last - it.first < PreviewStream.METERED_REQUEST })
    }

    @Test fun theQuestionNeverAppearsUnderTheFinger() {
        network(free = false)
        for (y in listOf(0.2f, 0.45f, 0.5f, 0.55f, 0.8f)) {
            touch(MotionEvent.ACTION_MOVE, panel.width / 2f, panel.height * y)
            peek()
            question()
            touch(MotionEvent.ACTION_UP, panel.width / 2f, panel.height * y)
            assertEquals("$y", View.GONE, overlay.visibility)
            assertEquals(false, field("pinnedPreview"))
        }
    }

    @Test fun consentIsForOneVideo() {
        network(free = false)
        peek()
        question()
        confirm()
        until("loading") { loaded() > 1024 * 1024 }
        peek(1)
        question()
        // Pinned by now: the finger is free to tap.
        assertTrue(prompt.text.contains("点按此处仅本次播放"))
    }

    @Test fun losingWifiAsksInTheMiddle() {
        network(free = true)
        cut = 1024 * 1024
        peek()
        until("player") { player != null && ranges.isNotEmpty() }
        val playing = player
        // The connection of the lost network breaks; the retry is on mobile data.
        network(free = false)
        val before = ranges.size
        cut = Int.MAX_VALUE
        question()
        assertEquals(before, ranges.size)
        assertSame(playing, player)
        assertEquals(View.VISIBLE, overlay.visibility)
        confirm()
        until("going on") { ranges.size > before }
        assertSame(playing, player)
        assertEquals(true, field("pinnedPreview"))
    }

    @Test fun aServerWithoutRangesIsDownloaded() {
        val whole = CopyOnWriteArrayList<String>()
        panel.previewHttp = PreviewStream.client().newBuilder().addInterceptor { chain ->
            whole += chain.request().url.host
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("OK").code(200)
                .body(ByteArray(10).toResponseBody()).build()
        }.build()
        network(free = true)
        peek()
        until("stream tried") { whole.isNotEmpty() }
        // The player of the stream is gone; the file path took over.
        until("fallback") { player == null }
        assertEquals(View.VISIBLE, overlay.visibility)
    }
}
