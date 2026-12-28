package com.james.easysave.playback

import android.app.Activity
import android.graphics.SurfaceTexture
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.view.Surface
import com.james.easysave.NetworkStatusChannel
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.view.TextureRegistry
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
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

/**
 * Build 195: when a preview may use the network. The clip is a WAV file: loading
 * needs no decoder, so the real player decides how much it reads.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PreviewPlaybackChannelTest {
    private class Messenger : BinaryMessenger {
        val handlers = HashMap<String, BinaryMessenger.BinaryMessageHandler?>()
        val events = CopyOnWriteArrayList<Map<*, *>>()
        override fun send(channel: String, message: ByteBuffer?) = send(channel, message, null)
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            message ?: return
            message.rewind()
            (StandardMethodCodec.INSTANCE.decodeEnvelope(message) as? Map<*, *>)?.let { events += it }
        }
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            handlers[channel] = handler
        }
        fun call(channel: String, method: String, arguments: Any?): Any? {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, arguments))
            message.rewind()
            var answer: Any? = null
            handlers.getValue(channel)!!.onMessage(message) { reply ->
                reply!!.rewind()
                answer = StandardMethodCodec.INSTANCE.decodeEnvelope(reply)
            }
            return answer
        }
    }

    private class Producer : TextureRegistry.SurfaceProducer {
        private val target = Surface(SurfaceTexture(0))
        var released = false
        override fun id() = 7L
        override fun release() { released = true }
        override fun setSize(width: Int, height: Int) = Unit
        override fun getWidth() = 1
        override fun getHeight() = 1
        override fun getSurface() = target
        override fun getForcedNewSurface() = target
        override fun setCallback(callback: TextureRegistry.SurfaceProducer.Callback?) = Unit
        override fun scheduleFrame() = Unit
        override fun handlesCropAndRotation() = true
    }

    private val producers = ArrayList<Producer>()
    private val textures = object : TextureRegistry {
        override fun createSurfaceTexture() = throw UnsupportedOperationException()
        override fun registerSurfaceTexture(texture: SurfaceTexture) = throw UnsupportedOperationException()
        override fun createImageTexture() = throw UnsupportedOperationException()
        override fun createSurfaceProducer(lifecycle: TextureRegistry.SurfaceLifecycle) =
            Producer().also { producers += it }
        override fun createSurfaceProducer() = createSurfaceProducer(TextureRegistry.SurfaceLifecycle.manual)
    }

    private val ranges = CopyOnWriteArrayList<LongRange>()
    private var clip = wav(44100, 2, 2, 20)
    private val client = PreviewStream.client().newBuilder().addInterceptor { chain ->
        val (first, last) = chain.request().header("Range")!!.removePrefix("bytes=").split("-").map { it.toInt() }
        val end = minOf(last, clip.size - 1)
        ranges += first.toLong()..end.toLong()
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("OK").code(206)
            .header("Content-Range", "bytes $first-$end/${clip.size}")
            .body(clip.copyOfRange(first, end + 1).toResponseBody()).build()
    }.build()

    private val messenger = Messenger()
    private lateinit var activity: Activity
    private lateinit var channel: PreviewPlaybackChannel

    private fun wav(rate: Int, channels: Int, width: Int, seconds: Int): ByteArray {
        val data = rate * channels * width * seconds
        return ByteBuffer.allocate(44 + data).order(ByteOrder.LITTLE_ENDIAN)
            .put("RIFF".toByteArray()).putInt(36 + data).put("WAVEfmt ".toByteArray()).putInt(16)
            .putShort(1).putShort(channels.toShort()).putInt(rate).putInt(rate * channels * width)
            .putShort((channels * width).toShort()).putShort((width * 8).toShort())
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
        shadowOf(manager).networkCallbacks.toList().forEach {
            it.onCapabilitiesChanged(manager.activeNetwork!!, capabilities)
        }
    }

    private fun call(method: String, vararg arguments: Pair<String, Any?>) =
        messenger.call("easysave/preview_playback", method, mapOf("session" to 1L, *arguments))

    private fun open(load: Boolean, key: String = "") {
        call("create", "load" to load, "key" to key, "request" to mapOf(
            "url" to "https://video.example/a", "headers" to emptyMap<String, String>(),
            "mediaHosts" to listOf(mapOf("domain" to "video.example")),
        ))
        messenger.call("easysave/preview_playback/events", "listen", null)
        call("start")
    }

    private fun until(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 10000
        while (!condition()) {
            assertTrue("$what: ${messenger.events.takeLast(3)} $ranges", System.currentTimeMillis() < end)
            // Also moves the clock of the player's own thread.
            ShadowLooper.shadowMainLooper().idleFor(Duration.ofMillis(5))
            Thread.sleep(5)
        }
    }

    /** For what must not happen: nothing reports a request that is not sent. */
    private fun rest(millis: Long = 400) {
        val end = System.currentTimeMillis() + millis
        while (System.currentTimeMillis() < end) {
            // Also moves the clock of the player's own thread.
            ShadowLooper.shadowMainLooper().idleFor(Duration.ofMillis(5))
            Thread.sleep(5)
        }
    }

    private fun hold(reason: String) = messenger.events.lastOrNull { it["hold"] == reason }
    private fun loaded() = ranges.sumOf { it.last - it.first + 1 }

    @Before fun start() {
        activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        channel = PreviewPlaybackChannel(activity, messenger, textures, client)
    }

    @After fun stop() {
        channel.dispose()
        assertTrue(producers.all { it.released })
        PlaybackCache.previews(activity).clear()
    }

    @Test fun swipingToAVideoOnMobileDataMakesNoRequest() {
        network(free = false)
        open(load = false)
        until("idle") { hold("idle") != null }
        assertEquals(true, hold("idle")!!["idleMetered"])
        rest()
        assertTrue(ranges.isEmpty())
        assertNull(hold("metered"))
    }

    @Test fun playingOnMobileDataAsksWithTheSizeAndLoadsAfterConsent() {
        network(free = false)
        open(load = true)
        until("question") { hold("metered") != null }
        assertEquals(clip.size, (hold("metered")!!["total"] as Number).toInt())
        assertEquals(listOf(0L..0L), ranges.toList())
        rest()
        assertEquals(1, ranges.size)
        call("load", "approved" to NetworkStatusChannel.meteredId(activity))
        until("loading") { loaded() > 1024 * 1024 }
        // Going to the background withdraws the consent.
        channel.background()
        channel.foreground()
        messenger.events.clear()
        call("load")
        until("asked again") { hold("metered") != null }
    }

    @Test fun readingAheadOnWifiStopsAfterThreeSeconds() {
        network(free = true)
        open(load = false)
        val second = 44100 * 4
        until("three seconds") { loaded() >= 3 * second }
        rest(800)
        // Three seconds end in the second block: no third one is requested.
        assertEquals(2L * PlaybackCache.BLOCK, loaded())
        assertNull(hold("metered"))
        call("play")
        until("the rest") { loaded() >= clip.size }
    }

    @Test fun readingAheadOnWifiStopsAtTwoMegabytes() {
        clip = wav(192000, 8, 2, 4)
        network(free = true)
        open(load = false)
        until("two megabytes") { loaded() >= PreviewStream.PRELOAD }
        rest(800)
        assertEquals(PreviewStream.PRELOAD, loaded())
    }

    @Test fun changingToMobileDataStopsAndAsks() {
        clip = wav(192000, 8, 2, 30)
        network(free = true)
        open(load = false)
        until("two megabytes") { loaded() >= PreviewStream.PRELOAD }
        network(free = false)
        rest()
        val before = ranges.size
        assertNull(hold("metered"))
        call("play")
        until("question") { hold("metered") != null }
        assertEquals(before, ranges.size)
        network(free = true)
        call("play")
        until("free again") { loaded() > PreviewStream.PRELOAD * 2 }
    }

    @Test fun aCompleteCopyPlaysOnMobileDataWithoutAQuestion() {
        network(free = true)
        open(load = true, key = "x|1|0")
        until("whole file") {
            PlaybackCache.previews(activity).session("preview", "x|1|0").coverage().second == clip.size.toLong()
        }
        call("release")
        network(free = false)
        ranges.clear()
        messenger.events.clear()
        open(load = true, key = "x|1|0")
        until("playing from disk") { messenger.events.any { (it["buffered"] as? Number)?.toLong() ?: 0L > 0L } }
        rest()
        assertTrue(ranges.isEmpty())
        assertNull(hold("metered"))
    }

    @Test fun aPartialCopyNamesWhatIsLeft() {
        network(free = true)
        open(load = false, key = "x|2|0")
        until("a whole block") {
            PlaybackCache.previews(activity).session("preview", "x|2|0").coverage().first >= PlaybackCache.BLOCK
        }
        call("release")
        network(free = false)
        messenger.events.clear()
        open(load = true, key = "x|2|0")
        until("question") { hold("metered") != null }
        assertTrue((hold("metered")!!["received"] as Number).toLong() >= PlaybackCache.BLOCK)
        assertEquals(clip.size, (hold("metered")!!["total"] as Number).toInt())
    }

    @Test fun memoryPressureTakesOnlyAnIdlePlayerInFront() {
        network(free = true)
        open(load = false)
        until("three seconds") { loaded() >= 3L * 44100 * 4 }
        channel.trimMemory(android.content.ComponentCallbacks2.TRIM_MEMORY_BACKGROUND)
        val released = messenger.events.any { it["released"] == "memory" }
        assertEquals(TrimState.of(true, false, false)
            .shouldRelease(android.content.ComponentCallbacks2.TRIM_MEMORY_BACKGROUND, false), released)
        call("release")
    }
}
