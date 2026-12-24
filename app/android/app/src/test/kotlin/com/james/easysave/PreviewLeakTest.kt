package com.james.easysave

import android.app.Activity
import android.graphics.SurfaceTexture
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.view.MotionEvent
import android.view.Surface
import com.james.easysave.playback.PlaybackCache
import com.james.easysave.playback.PreviewPlaybackChannel
import com.james.easysave.playback.PreviewStream
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.view.TextureRegistry
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.asResponseBody
import okio.Buffer
import okio.Source
import okio.Timeout
import okio.buffer
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowNetworkCapabilities
import java.lang.ref.WeakReference
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.time.Duration
import java.util.concurrent.atomic.AtomicLong

/** Build 196: a closed preview gives back its player, stream, buffers and threads. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PreviewLeakTest {
    private lateinit var activity: Activity
    private val served = AtomicLong()
    private val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        .put("RIFF".toByteArray()).putInt(36 + BYTES).put("WAVEfmt ".toByteArray()).putInt(16)
        .putShort(1).putShort(2).putInt(44100).putInt(44100 * 4).putShort(4).putShort(16)
        .put("data".toByteArray()).putInt(BYTES).array()
    private val client = PreviewStream.client().newBuilder().addInterceptor { chain ->
        val (first, last) = chain.request().header("Range")!!.removePrefix("bytes=").split("-").map { it.toInt() }
        val end = minOf(last, 44 + BYTES - 1)
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("OK").code(206)
            .header("Content-Range", "bytes $first-$end/${44 + BYTES}")
            .body(body(first, end + 1).asResponseBody(null, end - first + 1L)).build()
    }.build()

    private fun body(start: Int, end: Int) = object : Source {
        private var at = start
        override fun read(sink: Buffer, byteCount: Long): Long {
            if (at == end) return -1
            val n = minOf(byteCount, (end - at).toLong(), 8192L).toInt()
            sink.write(ByteArray(n) { if (at + it < 44) header[at + it] else 0 })
            at += n
            served.addAndGet(n.toLong())
            return n.toLong()
        }
        override fun timeout() = Timeout.NONE
        override fun close() = Unit
    }.buffer()

    private fun step() {
        ShadowLooper.shadowMainLooper().idleFor(Duration.ofMillis(5))
        Thread.sleep(5)
    }

    private fun until(what: String, condition: () -> Boolean) {
        val end = System.currentTimeMillis() + 30000
        while (!condition()) {
            assertTrue("$what: ${served.get()} bytes", System.currentTimeMillis() < end)
            step()
        }
    }

    private fun read(target: Any, name: String): Any? = generateSequence<Class<*>>(target.javaClass) { it.superclass }
        .firstNotNullOf { type -> type.declaredFields.firstOrNull { it.name == name } }
        .apply { isAccessible = true }.get(target)

    // Media3 also keeps one idle "BackgroundExecutor" thread for the whole process.
    private fun playerThreads() = Thread.getAllStackTraces().keys.count {
        it.isAlive && (it.name.startsWith("ExoPlayer:Playback") || it.name.startsWith("ExoPlayer:Loader"))
    }

    private fun collected(references: Map<String, WeakReference<Any>>) {
        val end = System.currentTimeMillis() + 10000
        while (references.values.any { it.get() != null } && System.currentTimeMillis() < end) {
            System.gc()
            step()
        }
        val kept = references.filterValues { it.get() != null }.keys
        assertTrue("still reachable: $kept", kept.isEmpty())
    }

    @Before fun start() {
        activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        PreviewPool.init(activity.application)
        val manager = activity.getSystemService(ConnectivityManager::class.java)
        val capabilities = ShadowNetworkCapabilities.newInstance()
        shadowOf(capabilities).addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        shadowOf(capabilities).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        shadowOf(manager).setNetworkCapabilities(manager.activeNetwork, capabilities)
    }

    @After fun stop() {
        PlaybackCache.previews(activity).clear()
    }

    @Test fun closedOverlayPreviewsAreReleased() {
        val threads = playerThreads()
        val references = LinkedHashMap<String, WeakReference<Any>>()
        overlay(references)
        until("player threads end") { playerThreads() <= threads }
        collected(references)
    }

    // In a frame of its own, so that no local variable holds anything.
    private fun overlay(references: MutableMap<String, WeakReference<Any>>) {
        val panel = SelectPanelView(activity) {}
        panel.previewHttp = client
        activity.setContentView(panel)
        val image = mapOf("url" to "https://image.example/a.jpg", "mediaHosts" to emptyList<Any>())
        panel.setItems(List(ROUNDS) {
            mapOf("thumbRequest" to image, "imageRequest" to image, "video" to true, "videoRequest" to mapOf(
                "url" to "https://video.example/$it", "headers" to emptyMap<String, String>(),
                "mediaHosts" to listOf(mapOf("domain" to "video.example")), "streamKey" to "leak|1|$it",
            ))
        })
        step()
        val show = SelectPanelView::class.java.getDeclaredMethod("showPreview", Int::class.javaPrimitiveType)
            .apply { isAccessible = true }
        repeat(ROUNDS) { round ->
            val before = served.get()
            show.invoke(panel, round)
            until("overlay $round") { read(panel, "mediaPlayer") != null && served.get() - before > MB }
            val play = read(panel, "videoPlay")!!
            references["player $round"] = WeakReference(read(panel, "mediaPlayer")!!)
            references["stream $round"] = WeakReference(read(play, "stream")!!)
            references["buffers $round"] = WeakReference(read(play, "control")!!)
            panel.dispatchTouchEvent(MotionEvent.obtain(0, 0, MotionEvent.ACTION_UP, 5f, 5f, 0))
        }
        references["panel"] = WeakReference(panel)
        panel.release()
        activity.setContentView(android.view.View(activity))
    }

    @Test fun closedViewerPreviewsAreReleased() {
        val threads = playerThreads()
        val references = LinkedHashMap<String, WeakReference<Any>>()
        viewer(references)
        until("player threads end") { playerThreads() <= threads }
        collected(references)
    }

    private fun viewer(references: MutableMap<String, WeakReference<Any>>) {
        val handlers = HashMap<String, BinaryMessenger.BinaryMessageHandler?>()
        val messenger = object : BinaryMessenger {
            override fun send(channel: String, message: ByteBuffer?) = Unit
            override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
            override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
                handlers[channel] = handler
            }
        }
        val textures = object : TextureRegistry {
            override fun createSurfaceTexture() = throw UnsupportedOperationException()
            override fun registerSurfaceTexture(texture: SurfaceTexture) = throw UnsupportedOperationException()
            override fun createImageTexture() = throw UnsupportedOperationException()
            override fun createSurfaceProducer() = createSurfaceProducer(TextureRegistry.SurfaceLifecycle.manual)
            override fun createSurfaceProducer(lifecycle: TextureRegistry.SurfaceLifecycle) =
                object : TextureRegistry.SurfaceProducer {
                    private val target = Surface(SurfaceTexture(0))
                    override fun id() = 7L
                    override fun release() = target.release()
                    override fun setSize(width: Int, height: Int) = Unit
                    override fun getWidth() = 1
                    override fun getHeight() = 1
                    override fun getSurface() = target
                    override fun getForcedNewSurface() = target
                    override fun setCallback(callback: TextureRegistry.SurfaceProducer.Callback?) = Unit
                    override fun scheduleFrame() = Unit
                    override fun handlesCropAndRotation() = true
                }
        }
        val channel = PreviewPlaybackChannel(activity, messenger, textures, client)
        fun call(method: String, vararg arguments: Pair<String, Any?>) {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, mapOf(*arguments)))
            message.rewind()
            handlers.getValue("easysave/preview_playback")!!.onMessage(message) {}
        }
        repeat(ROUNDS) { round ->
            val id = round + 1L
            val before = served.get()
            call("create", "session" to id, "load" to true, "key" to "leak|2|$round", "request" to mapOf(
                "url" to "https://video.example/$round", "headers" to emptyMap<String, String>(),
                "mediaHosts" to listOf(mapOf("domain" to "video.example")),
            ))
            call("start", "session" to id)
            until("viewer $round") { served.get() - before > MB }
            val session = (read(channel, "sessions") as Map<*, *>).values.single()!!
            references["player $round"] = WeakReference(read(session, "player")!!)
            references["stream $round"] = WeakReference(read(session, "stream")!!)
            references["buffers $round"] = WeakReference(read(session, "control")!!)
            references["session $round"] = WeakReference(session)
            call("release", "session" to id)
        }
        references["channel"] = WeakReference(channel)
        channel.dispose()
    }

    private companion object {
        const val ROUNDS = 5
        const val MB = 1024 * 1024
        const val BYTES = 44100 * 4 * 60
    }
}
