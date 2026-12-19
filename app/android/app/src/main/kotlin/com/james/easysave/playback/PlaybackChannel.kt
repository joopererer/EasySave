package com.james.easysave.playback

import android.app.Activity
import android.net.*
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.media3.common.*
import androidx.media3.datasource.DataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import com.james.easysave.drive.*
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.*
import io.flutter.view.TextureRegistry
import okhttp3.OkHttpClient
import java.net.InetAddress
import java.util.concurrent.Executors

internal class PlaybackChannel(private val activity: Activity, private val engine: FlutterEngine) :
    EventChannel.StreamHandler {
    private val cm = activity.getSystemService(ConnectivityManager::class.java)
    private val auth = DriveAuthManager.getInstance(activity)
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val methods = MethodChannel(engine.dartExecutor.binaryMessenger, "easysave/playback")
    private val events = EventChannel(engine.dartExecutor.binaryMessenger, "easysave/playback/events")
    private var sink: EventChannel.EventSink? = null
    @Volatile private var current: Session? = null

    private fun wifi(): Network? {
        val n = cm.activeNetwork ?: return null
        val caps = cm.getNetworkCapabilities(n) ?: return null
        return n.takeIf {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        }
    }

    init {
        events.setStreamHandler(this)
        methods.setMethodCallHandler { call, result ->
            val id = call.argument<Number>("session")?.toLong()
            val active = current?.takeIf { it.id == id }
            when (call.method) {
                "wifi" -> return@setMethodCallHandler result.success(wifi() != null)
                "create" -> {
                    stop()
                    val network = wifi() ?: return@setMethodCallHandler result.error("wifi", null, null)
                    val asset = call.argument<String>("asset").orEmpty()
                    val file = call.argument<String>("file").orEmpty()
                    if (id == null || !asset.matches(Regex(".+:.+#[0-9]+:main")) ||
                        !file.matches(Regex("[a-zA-Z0-9_-]+")))
                        return@setMethodCallHandler result.error("binding", null, null)
                    try {
                        val session = Session(id, asset, file, network)
                        current = session
                        session.start()
                        return@setMethodCallHandler result.success(session.surface.id())
                    } catch (_: Exception) {
                        stop()
                        return@setMethodCallHandler result.error("player", null, null)
                    }
                }
                "release" -> if (active != null) stop()
                "pause" -> active?.player?.pause()
                "play" -> active?.let { if (it.valid()) it.player.play() }
                else -> return@setMethodCallHandler result.notImplemented()
            }
            result.success(null)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) { sink = events }
    override fun onCancel(arguments: Any?) { sink = null; stop() }

    fun stop() {
        val old = current ?: return
        current = null
        old.release()
    }

    fun dispose() {
        stop()
        worker.shutdownNow()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
    }

    private inner class Session(
        val id: Long, val asset: String, val file: String, val network: Network,
    ) : Player.Listener, Runnable {
        private val epoch = auth.playbackEpoch.get()
        private val account = auth.thumbnailAccountKey()
        private val started = SystemClock.elapsedRealtime()
        private val tag = "[PLAYBACK] file=${DriveLog.shortHash(file)}"
        private var buffers = 0
        private var first = false
        private var ratio = 1.0
        private var stream: DriveStream? = null
        val surface = engine.renderer.createSurfaceProducer()
        val player = ExoPlayer.Builder(activity).build()
        private val listener = object : ConnectivityManager.NetworkCallback() {
            override fun onLost(n: Network) {
                if (n == network) main.post { fail("wifi") }
            }
            override fun onAvailable(n: Network) {
                if (n != network) main.post { fail("wifi") }
            }
            override fun onCapabilitiesChanged(n: Network, caps: NetworkCapabilities) {
                main.post { valid() }
            }
        }

        private fun guard() {
            if (current !== this) throw PlaybackFailure("cancelled")
            if (network != wifi()) throw PlaybackFailure("wifi")
            if (epoch != auth.playbackEpoch.get() || account == null || account != auth.thumbnailAccountKey() ||
                !auth.hasDriveScopeCached() || auth.needsReauth()) throw PlaybackFailure("auth")
        }

        fun valid(): Boolean = try {
            guard()
            true
        } catch (e: PlaybackFailure) {
            fail(e.reason)
            false
        }

        fun start() {
            DriveLog.d("$tag event=start")
            cm.registerDefaultNetworkCallback(listener)
            surface.setSize(1, 1)
            surface.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    if (current === this@Session) player.setVideoSurface(surface.surface)
                }
                override fun onSurfaceCleanup() {
                    if (current === this@Session) player.clearVideoSurface()
                }
            })
            player.setVideoSurface(surface.surface)
            player.setAudioAttributes(AudioAttributes.DEFAULT, true)
            player.addListener(this)
            main.post(this)
            worker.execute {
                try {
                    val source = resolve()
                    main.post {
                        if (!valid()) return@post
                        stream = source
                        val factory = ProgressiveMediaSource.Factory(DataSource.Factory { DriveDataSource(source) })
                            .setLoadErrorHandlingPolicy(object : DefaultLoadErrorHandlingPolicy() {
                                override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo) =
                                    C.TIME_UNSET
                            })
                        player.setMediaSource(factory.createMediaSource(MediaItem.fromUri("playback:///clip.mp4")))
                        player.prepare()
                        player.play()
                    }
                } catch (e: Exception) {
                    main.post { fail((e as? PlaybackFailure)?.reason ?: "binding") }
                }
            }
        }

        private fun resolve(): DriveStream {
            guard()
            val client = OkHttpClient.Builder().socketFactory(network.socketFactory)
                .proxy(java.net.Proxy.NO_PROXY)
                .dns(object : okhttp3.Dns {
                    override fun lookup(hostname: String): List<InetAddress> {
                        guard()
                        return network.getAllByName(hostname).toList()
                    }
                })
                .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
                .addNetworkInterceptor { chain -> guard(); chain.proceed(chain.request()) }
                .build()
            return DriveUploadStore(activity).use { store ->
                val remote = store.getRemoteMediaCache(file)
                val job = store.getJob(asset)
                if (remote?.trashed == true || (remote != null && remote.assetId != asset) ||
                    job?.state == DriveJobState.CLOUD_MISSING ||
                    (job?.state == DriveJobState.DONE && job.driveFileId != file))
                    throw PlaybackFailure("binding")
                val done = job?.takeIf { it.state == DriveJobState.DONE }
                DriveStream(asset, file, auth.tokenProvider(checkAccess = ::guard), client, ::guard,
                    (remote?.size ?: done?.expectedSize)?.takeIf { it > 0 },
                    (remote?.md5 ?: done?.md5)?.takeIf { it.isNotBlank() },
                    onChanged = { main.post { fail("changed") } }) {
                    DriveLog.d("$tag event=http status=$it")
                }
            }
        }

        override fun run() {
            if (!valid()) return
            emit()
            main.postDelayed(this, 250)
        }

        private fun emit(error: String? = null, ended: Boolean = false) {
            if (current !== this) return
            sink?.success(mapOf("session" to id, "first" to first, "ratio" to ratio,
                "position" to player.currentPosition, "duration" to player.duration.coerceAtLeast(0),
                "playing" to player.playWhenReady, "buffering" to (player.playbackState == Player.STATE_BUFFERING),
                "error" to error, "ended" to ended))
        }

        private fun fail(reason: String, status: Int = 0) {
            if (current !== this) return
            DriveLog.w("$tag event=error type=$reason status=$status")
            emit(reason)
            stop()
        }

        override fun onPlayerError(error: PlaybackException) {
            val cause = generateSequence<Throwable>(error) { it.cause }.filterIsInstance<PlaybackFailure>().firstOrNull()
            fail(cause?.reason ?: "decoder", cause?.status ?: 0)
        }

        override fun onRenderedFirstFrame() {
            if (!first && valid()) {
                first = true
                DriveLog.d("$tag event=first_frame elapsedMs=${SystemClock.elapsedRealtime() - started}")
                emit()
            }
        }

        override fun onVideoSizeChanged(size: VideoSize) {
            if (current !== this || size.width <= 0 || size.height <= 0) return
            surface.setSize(size.width, size.height)
            ratio = size.width.toDouble() * size.pixelWidthHeightRatio / size.height
            emit()
        }

        override fun onPlaybackStateChanged(state: Int) {
            if (current !== this) return
            if (state == Player.STATE_BUFFERING) DriveLog.d("$tag event=buffer count=${++buffers}")
            emit(ended = state == Player.STATE_ENDED)
            if (state == Player.STATE_ENDED) stop()
        }

        fun release() {
            main.removeCallbacks(this)
            stream?.cancel()
            runCatching { cm.unregisterNetworkCallback(listener) }
            player.removeListener(this)
            player.pause()
            player.clearVideoSurface()
            player.release()
            surface.release()
            DriveLog.d("$tag event=end buffers=$buffers")
        }
    }
}
