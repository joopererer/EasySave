package com.james.easysave.playback

import android.app.Activity
import android.content.Context
import android.content.ComponentCallbacks2
import android.content.SharedPreferences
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

// Pressure threshold only. The session state determines whether it is safe to release.
@Suppress("DEPRECATION")
internal fun releaseForTrim(level: Int) =
    level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
        level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN

internal enum class TrimState {
    LOADING, PLAYING, PAUSED;

    @Suppress("DEPRECATION")
    fun shouldRelease(level: Int, background: Boolean): Boolean {
        if (!releaseForTrim(level)) return false
        return if (level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) background else this == PAUSED
    }

    companion object {
        fun of(paused: Boolean, firstFrame: Boolean, playing: Boolean) = when {
            paused -> PAUSED
            firstFrame && playing -> PLAYING
            else -> LOADING
        }
    }
}

internal class PlaybackChannel(private val activity: Activity, private val engine: FlutterEngine) :
    EventChannel.StreamHandler {
    private val cm = activity.getSystemService(ConnectivityManager::class.java)
    private val auth = DriveAuthManager.getInstance(activity)
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val durations = Executors.newSingleThreadExecutor()
    private val methods = MethodChannel(engine.dartExecutor.binaryMessenger, "easysave/playback")
    private val events = EventChannel(engine.dartExecutor.binaryMessenger, "easysave/playback/events")
    private var sink: EventChannel.EventSink? = null
    @Volatile private var current: Session? = null
    private var backgroundAt: Long? = null
    private val timeout = Runnable { if (backgroundAt != null) stop("timeout") }
    private val prefs = activity.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private val settingsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == "flutter.driveWifiOnly") {
            pending = null
            current?.revoke()
        }
    }

    internal data class Scope(val id: Long, val asset: String, val file: String, val account: String,
        val epoch: Long, val network: Network, val cellular: Boolean) {
        val live get() = asset.endsWith(":live_video")
        fun retryAfterGap(previous: Scope?) =
            cellular && !live && previous?.copy(id = id) == this

        fun validate(session: Long, media: String, remote: String, identity: String?, generation: Long,
                     active: Network?, accepted: Boolean, cacheOnly: Boolean): String? = when {
            id != session || asset != media || file != remote -> "binding"
            epoch != generation || account != identity -> "auth"
            network != active -> "wifi"
            cellular && !cacheOnly && !accepted -> "wifi"
            else -> null
        }
    }
    private var pending: Scope? = null
    private var failedCacheScope: Scope? = null
    private var cachedOnly = false
    // Keep an exact lookup usable for a later hold, including a cellular
    // cache preflight, without persisting an unverified history binding.
    private val resolvedMotion = android.util.LruCache<Pair<Long, String>, String>(128)
    private fun Scope.mediaFile() = file.ifEmpty {
        resolvedMotion.get(epoch to asset).orEmpty()
    }
    private val changes = object : ConnectivityManager.NetworkCallback() {
        override fun onLost(network: Network) = changed(network, true)
        override fun onAvailable(network: Network) = changed(network, false)
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = changed(network, false)
        private fun changed(n: Network, lost: Boolean) {
            main.post {
                pending?.let {
                    if ((lost && it.network == n) || it.network != route(it.cellular)) pending = null
                }
                current?.let {
                    if (lost && it.network == n) it.switchNetwork() else it.valid()
                }
            }
        }
    }

    fun background() {
        if (backgroundAt != null) return
        backgroundAt = SystemClock.elapsedRealtime()
        pending = null
        current?.pause("background")
        main.postDelayed(timeout, 300_000L)
    }

    fun foreground() {
        main.removeCallbacks(timeout)
        val since = backgroundAt ?: return
        backgroundAt = null
        if (SystemClock.elapsedRealtime() - since >= 300_000L) stop("timeout")
    }

    private fun route(cellular: Boolean): Network? {
        val n = cm.activeNetwork ?: return null
        val caps = cm.getNetworkCapabilities(n) ?: return null
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
            !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) return null
        val mobile = caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
        val wifi = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        return n.takeIf {
            if (cellular) mobile && !wifi
            else wifi && !mobile && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        }
    }

    private fun probe(call: MethodCall, result: MethodChannel.Result) {
        val retry = failedCacheScope
        failedCacheScope = null
        pending = null
        cachedOnly = false
        val cellular = route(false) == null
        val network = route(cellular) ?: return result.success(false)
        val id = call.argument<Number>("session")?.toLong() ?: return result.success(false)
        val account = auth.thumbnailAccountKey() ?: return result.error("auth", null, null)
        val scope = Scope(id, call.argument<String>("asset").orEmpty(), call.argument<String>("file").orEmpty(),
            account, auth.playbackEpoch.get(), network, cellular)
        pending = scope
        if (!cellular) return result.success(true)
        // Only an immediate retry of the same ordinary playback on the same
        // route may skip the preflight after a verified gap. Never carry it
        // across a network switch or into another live hold.
        if (call.argument<Boolean>("forceConfirm") == true && scope.retryAfterGap(retry))
            return result.success("cellular")
        worker.execute {
            val complete = runCatching {
                val size = DriveUploadStore(activity).use { store ->
                    store.getRemoteMediaCache(scope.mediaFile())?.size ?: store.getJob(scope.asset)?.expectedSize
                }
                val file = scope.mediaFile()
                file.isNotEmpty() && PlaybackCache.get(activity).session(account, file).complete(size?.takeIf { it > 0 })
            }.getOrDefault(false)
            main.post {
                if (pending !== scope || network != route(true)) result.success(false)
                else {
                    cachedOnly = complete
                    result.success(if (complete) "cached" else "cellular")
                }
            }
        }
    }

    private fun confirmation(scope: Scope, accepted: Boolean) {
        val result = if (accepted) "accept" else "cancel"
        DriveLog.d("${scope.tag} event=cellular_confirm result=$result")
    }

    private val Scope.tag get() = "[PLAYBACK] file=${DriveLog.shortHash(file.ifEmpty { asset })}" +
        if (live) " kind=live" else ""

    private fun videoDuration(call: MethodCall, result: MethodChannel.Result) {
        val network = route(false) ?: return result.success(null)
        val epoch = auth.playbackEpoch.get()
        val asset = call.argument<String>("asset").orEmpty()
        val file = call.argument<String>("file").orEmpty()
        if (!asset.endsWith(":main") || file.isEmpty()) return result.success(null)
        durations.execute {
            val ms = runCatching {
                fun guard() {
                    if (route(false) != network || auth.playbackEpoch.get() != epoch ||
                        !auth.hasDriveScopeCached() || auth.needsReauth() || durations.isShutdown)
                        throw PlaybackFailure("cancelled")
                }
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
                    .addNetworkInterceptor { chain -> guard(); chain.proceed(chain.request()) }.build()
                var duration: Long? = null
                val stream = DriveStream(asset, file, auth.tokenProvider(checkAccess = ::guard), client, ::guard,
                    onDuration = { duration = it })
                try {
                    stream.Reader().open()
                    guard()
                    duration
                } finally { stream.cancel() }
            }.getOrNull()
            main.post { result.success(ms.takeIf { auth.playbackEpoch.get() == epoch }) }
        }
    }

    init {
        prefs.registerOnSharedPreferenceChangeListener(settingsListener)
        cm.registerDefaultNetworkCallback(changes)
        events.setStreamHandler(this)
        methods.setMethodCallHandler { call, result ->
            val id = call.argument<Number>("session")?.toLong()
            val active = current?.takeIf { it.id == id }
            when (call.method) {
                "videoDuration" -> return@setMethodCallHandler videoDuration(call, result)
                "playbackCacheSize", "clearPlaybackCache" -> {
                    worker.execute {
                        try {
                            val cache = PlaybackCache.get(activity)
                            // One entry in the settings covers both caches; they share nothing else.
                            val previews = PlaybackCache.previews(activity)
                            if (call.method == "clearPlaybackCache") {
                                val cleared = listOf(cache.clear(), previews.clear())
                                if (false in cleared) throw IOException()
                            }
                            val bytes = cache.size() + previews.size()
                            main.post { result.success(bytes) }
                        } catch (_: Exception) {
                            main.post { result.error("cache", null, null) }
                        }
                    }
                    return@setMethodCallHandler
                }
                "wifi" -> return@setMethodCallHandler probe(call, result)
                "create" -> {
                    if (backgroundAt != null) return@setMethodCallHandler result.error("background", null, null)
                    stop("replace")
                    val scope = pending
                    pending = null
                    val asset = call.argument<String>("asset").orEmpty()
                    val file = call.argument<String>("file").orEmpty()
                    if (id == null || !asset.matches(Regex(".+:.+#[0-9]+:(main|live_video)")) ||
                        (!file.matches(Regex("[a-zA-Z0-9_-]+")) && !(file.isEmpty() && scope?.live == true)))
                        return@setMethodCallHandler result.error("binding", null, null)
                    if (scope == null)
                        return@setMethodCallHandler result.error("wifi", null, null)
                    val blocked = scope.validate(id, asset, file, auth.thumbnailAccountKey(),
                        auth.playbackEpoch.get(), route(scope.cellular), call.argument<Boolean>("accepted") == true,
                        cachedOnly)
                    if (blocked != null) return@setMethodCallHandler result.error(blocked, null, null)
                    if (scope.cellular && !cachedOnly) {
                        confirmation(scope, true)
                    }
                    try {
                        val session = Session(scope, cachedOnly,
                            call.argument<Number>("position")?.toLong()?.coerceAtLeast(0L) ?: 0L,
                            call.argument<Boolean>("muted") == true)
                        current = session
                        session.start()
                        return@setMethodCallHandler result.success(session.surface.id())
                    } catch (_: Exception) {
                        stop("error")
                        return@setMethodCallHandler result.error("player", null, null)
                    }
                }
                "release" -> {
                    if (pending?.id == id) {
                        pending?.takeIf { it.cellular && !cachedOnly }?.let { confirmation(it, false) }
                        pending = null
                    }
                    if (active != null) stop(if (call.argument<String>("reason") == "timeout") "timeout" else "page")
                }
                "pause" -> {
                    if (call.argument<String>("reason") == "background") background()
                    else active?.pause("user")
                }
                "play" -> if (backgroundAt == null) active?.resume()
                "seek" -> call.argument<Number>("position")?.let { active?.seek(it.toLong()) }
                "mute" -> active?.player?.volume = if (active?.scope?.live == true || call.argument<Boolean>("muted") == true) 0f else 1f
                else -> return@setMethodCallHandler result.notImplemented()
            }
            result.success(null)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) { sink = events }
    override fun onCancel(arguments: Any?) { sink = null; stop("page") }

    fun trimMemory(level: Int) {
        val state = current?.trimState ?: return
        val release = state.shouldRelease(level, backgroundAt != null)
        DriveLog.d("[PLAYBACK] event=trim level=$level release=$release state=${state.name.lowercase()}")
        if (release) stop("memory")
    }

    fun stop(reason: String) {
        val old = current ?: return
        current = null
        if (reason == "timeout" || reason == "memory") {
            sink?.success(mapOf("session" to old.id, "released" to true, "reason" to reason))
        }
        old.release(reason)
    }

    fun dispose() {
        pending = null
        prefs.unregisterOnSharedPreferenceChangeListener(settingsListener)
        runCatching { cm.unregisterNetworkCallback(changes) }
        main.removeCallbacks(timeout)
        stop("engine")
        worker.shutdownNow()
        durations.shutdownNow()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
    }

    private inner class Session(
        val scope: Scope, val cacheOnly: Boolean, val initialPosition: Long, val muted: Boolean,
    ) : Player.Listener, Runnable {
        val id = scope.id
        val network = scope.network
        private val file = scope.mediaFile()
        private val asset = scope.asset
        private val account = scope.account
        private val epoch = scope.epoch
        private var expired = false
        private var switching = false
        private var continueAfterSwitch = false
        private val started = SystemClock.elapsedRealtime()
        private val tag = scope.tag
        private var buffers = 0
        private var first = false
        private var ratio = 1.0
        private var stream: DriveStream? = null
        private var paused = false
        val trimState get() = TrimState.of(paused, first, player.isPlaying)
        private var pendingSeek: Long? = null

        fun pause(reason: String) {
            if (reason != "network") continueAfterSwitch = false
            if (scope.cellular && (reason == "background" || reason == "ended")) expired = true
            if (paused || current !== this) return
            paused = true
            stream?.pause()
            player.pause()
            DriveLog.d("$tag event=pause reason=$reason")
            emit()
        }

        fun resume() {
            if (expired) return restart()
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
            if (expired) return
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
        fun revoke() {
            if (!scope.cellular) return
            expired = true
            pause("settings")
        }

        private fun restart(forceConfirm: Boolean = false) {
            if (current !== this || backgroundAt != null) return
            if (epoch != auth.playbackEpoch.get() || account != auth.thumbnailAccountKey())
                return fail("auth")
            val position = pendingSeek ?: player.currentPosition.coerceAtLeast(initialPosition.takeIf { !first } ?: 0L)
            sink?.success(mapOf("session" to id, "restart" to true, "position" to position,
                "muted" to (player.volume == 0f), "forceConfirm" to forceConfirm))
            stop("network")
        }

        fun switchNetwork() {
            if (current !== this || switching) return
            if (scope.live) return fail("wifi")
            switching = true
            expired = true
            continueAfterSwitch = !paused
            pause("network")
            stream?.cancel()
            // Android may report loss before the replacement is validated.
            fun waitForRoute(left: Int) {
                if (current !== this) return
                if (route(true) != null || route(false) != null) {
                    if (continueAfterSwitch && backgroundAt == null) restart()
                } else if (left > 0) main.postDelayed({ waitForRoute(left - 1) }, 100)
                else fail("wifi")
            }
            waitForRoute(30)
        }

        private fun guard() {
            if (current !== this) throw PlaybackFailure("cancelled")
            if (network != route(scope.cellular)) throw PlaybackFailure("wifi")
            if (epoch != auth.playbackEpoch.get() || account != auth.thumbnailAccountKey() ||
                !auth.hasDriveScopeCached() || auth.needsReauth()) throw PlaybackFailure("auth")
        }

        fun valid(): Boolean = try {
            guard()
            !switching
        } catch (e: PlaybackFailure) {
            if (e.reason == "wifi") switchNetwork() else fail(e.reason)
            false
        }

        fun start() {
            DriveLog.d("$tag event=start cellular=${scope.cellular} cacheOnly=$cacheOnly")
            if (muted || scope.live) player.volume = 0f
            surface.setSize(1, 1)
            surface.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    DriveLog.d("$tag event=surface state=available current=${current === this@Session}")
                    if (current === this@Session) player.setVideoSurface(surface.surface)
                }
                override fun onSurfaceCleanup() {
                    DriveLog.d("$tag event=surface state=cleanup current=${current === this@Session}")
                    if (current === this@Session) player.clearVideoSurface()
                }
            })
            player.setVideoSurface(surface.surface)
            player.setAudioAttributes(AudioAttributes.DEFAULT, !scope.live)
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
                        player.setMediaSource(factory.createMediaSource(MediaItem.fromUri("playback:///clip.mp4")),
                            initialPosition)
                        DriveLog.d("$tag event=prepare elapsedMs=${SystemClock.elapsedRealtime() - started}")
                        player.prepare()
                        if (!paused) player.play()
                    }
                } catch (e: Exception) {
                    main.post { if (valid()) fail((e as? PlaybackFailure)?.reason ?: "binding") }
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
                .addNetworkInterceptor { chain ->
                    guard()
                    if (cacheOnly && chain.request().header("Range") != null) throw PlaybackFailure("confirm")
                    chain.proceed(chain.request())
                }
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
                    cache = file.takeIf { it.isNotEmpty() }?.let { PlaybackCache.get(activity).session(account, it) },
                    resolvedCache = {
                        resolvedMotion.put(epoch to asset, it)
                        PlaybackCache.get(activity).session(account, it)
                    },
                    cacheOnly = cacheOnly,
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
            if (cause?.reason == "confirm") {
                if (!scope.live) failedCacheScope = scope
                return restart(forceConfirm = !scope.live)
            }
            fail(cause?.reason ?: "decoder", cause?.status ?: 0)
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            if (!playWhenReady && !paused && current === this) pause("player")
        }

        override fun onRenderedFirstFrame() {
            if (!first && valid()) {
                first = true
                if (cacheOnly) DriveLog.d("$tag event=cellular_cached_play")
                val bitrate = player.videoFormat?.bitrate ?: -1
                if (bitrate > 0) DriveLog.d("$tag event=format bitrate=$bitrate")
                DriveLog.d("$tag event=first_frame elapsedMs=${SystemClock.elapsedRealtime() - started}")
                emit()
            }
        }

        override fun onVideoSizeChanged(size: VideoSize) {
            if (current !== this || size.width <= 0 || size.height <= 0) return
            if (scope.live) DriveLog.d("$tag event=size width=${size.width} height=${size.height} first=$first")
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
            val bytes = stream?.cancel { request, read ->
                DriveLog.d("$tag event=release_snapshot request=$request bytes=$read")
            } ?: 0L
            player.removeListener(this)
            player.pause()
            player.clearVideoSurface()
            player.release()
            surface.release()
            DriveLog.d("$tag event=release reason=$reason buffers=$buffers bytes=$bytes")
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

    override fun callEnd(call: Call) = report(call, false)
    override fun callFailed(call: Call, ioe: IOException) = report(call, true)

    private fun report(call: Call, failed: Boolean) {
        val op = if (call.request().header("Range") == null) "meta" else "media"
        val elapsed = SystemClock.elapsedRealtime() - start
        // responseBodyEnd may never fire when a loader is interrupted.
        val trace = call.request().tag(MediaRead::class.java)
        if (trace != null) bytes = if (call.isCanceled()) trace.bytes.get() else maxOf(bytes, trace.bytes.get())
        val result = when {
            call.isCanceled() -> "cancelled"
            failed -> "failed"
            else -> "complete"
        }
        DriveLog.d("$tag event=http op=$op status=$status bytes=$bytes elapsedMs=$elapsed request=${trace?.id ?: 0} result=$result")
    }
}
