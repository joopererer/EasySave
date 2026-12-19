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
import okhttp3.Call
import okhttp3.EventListener
import okhttp3.Response
import java.io.IOException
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
    private var backgroundAt: Long? = null
    private val timeout = Runnable { if (backgroundAt != null) stop("timeout") }

    fun background() {
        if (backgroundAt != null) return
        backgroundAt = SystemClock.elapsedRealtime()
        current?.pause("background")
        main.postDelayed(timeout, 300_000L)
    }

    fun foreground() {
        main.removeCallbacks(timeout)
        val since = backgroundAt ?: return
        backgroundAt = null
        if (SystemClock.elapsedRealtime() - since >= 300_000L) stop("timeout")
    }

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
                "playbackCacheSize", "clearPlaybackCache" -> {
                    worker.execute {
                        try {
                            val cache = PlaybackCache.get(activity)
                            if (call.method == "clearPlaybackCache" && !cache.clear()) throw IOException()
                            val bytes = cache.size()
                            main.post { result.success(bytes) }
                        } catch (_: Exception) {
                            main.post { result.error("cache", null, null) }
                        }
                    }
                    return@setMethodCallHandler
                }
                "wifi" -> return@setMethodCallHandler result.success(wifi() != null)
                "create" -> {
                    if (backgroundAt != null) return@setMethodCallHandler result.error("background", null, null)
                    stop("replace")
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
                        stop("error")
                        return@setMethodCallHandler result.error("player", null, null)
                    }
                }
                "release" -> if (active != null) stop(if (call.argument<String>("reason") == "timeout") "timeout" else "page")
                "pause" -> active?.pause(if (call.argument<String>("reason") == "background") "background" else "user")
                "play" -> if (backgroundAt == null) active?.resume()
                "seek" -> call.argument<Number>("position")?.let { active?.seek(it.toLong()) }
                "mute" -> active?.player?.volume = if (call.argument<Boolean>("muted") == true) 0f else 1f
                else -> return@setMethodCallHandler result.notImplemented()
            }
            result.success(null)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) { sink = events }
    override fun onCancel(arguments: Any?) { sink = null; stop("page") }

    fun stop(reason: String) {
        val old = current ?: return
        current = null
        if (reason == "timeout" || reason == "memory") {
            sink?.success(mapOf("session" to old.id, "released" to true))
        }
        old.release(reason)
    }

    fun dispose() {
        main.removeCallbacks(timeout)
        stop("engine")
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
        private var paused = false
        private var pendingSeek: Long? = null

        fun pause(reason: String) {
            if (paused || current !== this) return
            paused = true
            stream?.pause()
            player.pause()
            DriveLog.d("$tag event=pause reason=$reason")
            emit()
        }

        fun resume() {
            if (!valid()) return
            paused = false
            pendingSeek?.let { player.seekTo(it) }
            pendingSeek = null
            stream?.resume()
            player.play()
            DriveLog.d("$tag event=resume reason=user")
            emit()
        }

        fun seek(position: Long) {
            if (!valid() || !player.isCurrentMediaItemSeekable || player.duration <= 0) return
            val target = position.coerceIn(0L, player.duration)
            DriveLog.d("$tag event=seek reason=user positionMs=$target")
            // Media3 may seek in its buffer while paused. If it needs a new
            // range the loader will wait at the stream gate until resume.
            pendingSeek = null
            player.seekTo(target)
            emit()
        }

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
                        if (paused) source.pause()
                        val factory = ProgressiveMediaSource.Factory(DataSource.Factory { DriveDataSource(source) })
                            .setLoadErrorHandlingPolicy(object : DefaultLoadErrorHandlingPolicy() {
                                override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo) =
                                    C.TIME_UNSET
                            })
                        player.setMediaSource(factory.createMediaSource(MediaItem.fromUri("playback:///clip.mp4")))
                        player.prepare()
                        if (!paused) player.play()
                    }
                } catch (e: Exception) {
                    main.post { fail((e as? PlaybackFailure)?.reason ?: "binding") }
                }
            }
        }

        private fun resolve(): DriveStream {
            guard()
            val client = OkHttpClient.Builder().socketFactory(network.socketFactory)
                .eventListenerFactory { PlaybackHttpLog(tag) }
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
                    onChanged = { main.post { fail("changed") } },
                    onMetadata = { size -> DriveLog.d("$tag event=file sizeBytes=$size") },
                    cache = PlaybackCache.get(activity).session(account ?: throw PlaybackFailure("auth"), file),
                    onCache = { state, bytes -> DriveLog.d("$tag event=cache $state bytes=$bytes") })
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
                "position" to (pendingSeek ?: player.currentPosition), "duration" to player.duration.coerceAtLeast(0),
                "playing" to (!paused && player.playWhenReady), "buffering" to (player.playbackState == Player.STATE_BUFFERING),
                "buffered" to player.bufferedPosition, "seekable" to player.isCurrentMediaItemSeekable,
                "muted" to (player.volume == 0f),
                "error" to error, "ended" to ended))
        }

        private fun fail(reason: String, status: Int = 0) {
            if (current !== this) return
            DriveLog.w("$tag event=error type=$reason status=$status")
            emit(reason)
            stop("error")
        }

        override fun onPlayerError(error: PlaybackException) {
            // A socket failure can beat the network callback on Wi-Fi loss.
            if (!valid()) return
            val cause = generateSequence<Throwable>(error) { it.cause }.filterIsInstance<PlaybackFailure>().firstOrNull()
            fail(cause?.reason ?: "decoder", cause?.status ?: 0)
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            if (!playWhenReady && !paused && current === this) pause("player")
        }

        override fun onRenderedFirstFrame() {
            if (!first && valid()) {
                first = true
                val bitrate = player.videoFormat?.bitrate ?: -1
                if (bitrate > 0) DriveLog.d("$tag event=format bitrate=$bitrate")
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
            if (state == Player.STATE_ENDED) {
                DriveLog.d("$tag event=end buffers=$buffers")
                pause("ended")
                pendingSeek = 0L
            }
            emit(ended = state == Player.STATE_ENDED)
        }

        fun release(reason: String) {
            main.removeCallbacks(this)
            stream?.cancel()
            runCatching { cm.unregisterNetworkCallback(listener) }
            player.removeListener(this)
            player.pause()
            player.clearVideoSurface()
            player.release()
            surface.release()
            DriveLog.d("$tag event=release reason=$reason buffers=$buffers")
        }
    }
}

// Each redirect and auth retry creates a separate Call. Do not log request
// objects, HTTP headers, redirect targets or exception messages.
private class PlaybackHttpLog(private val tag: String) : EventListener() {
    private val start = SystemClock.elapsedRealtime()
    private var status = 0
    private var bytes = 0L

    override fun responseHeadersEnd(call: Call, response: Response) {
        status = response.code
    }

    override fun responseBodyEnd(call: Call, byteCount: Long) {
        bytes = byteCount
    }

    override fun callEnd(call: Call) = report(call)
    override fun callFailed(call: Call, ioe: IOException) = report(call)

    private fun report(call: Call) {
        val op = if (call.request().header("Range") == null) "meta" else "media"
        val elapsed = SystemClock.elapsedRealtime() - start
        // responseBodyEnd may never fire when a loader is interrupted.
        bytes = maxOf(bytes, call.request().tag(java.util.concurrent.atomic.AtomicLong::class.java)?.get() ?: 0L)
        DriveLog.d("$tag event=http op=$op status=$status bytes=$bytes elapsedMs=$elapsed")
    }
}
