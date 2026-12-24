package com.james.easysave.playback

import android.app.Activity
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.datasource.DataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import com.james.easysave.NativeLog
import com.james.easysave.NativeMediaRequest
import com.james.easysave.NetworkStatusChannel
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import okhttp3.OkHttpClient
import java.util.concurrent.Executors

/**
 * Stops reading ahead after three seconds of video while nobody asked to play.
 *
 * On a metered network a playing video is loaded at most [METERED_MAX_US] ahead,
 * and again once less than [METERED_MIN_US] is left. Fifteen seconds outlast a
 * short loss of mobile signal, and are all that is wasted when the user leaves.
 * The gap lets the radio rest instead of trickling. A free network keeps the
 * fifty seconds of Media3.
 */
internal class PreviewLoadControl(@Volatile var limited: Boolean = true) : DefaultLoadControl() {
    companion object {
        const val PRELOAD_US = 3_000_000L
        const val METERED_MAX_US = 15_000_000L
        const val METERED_MIN_US = 10_000_000L
    }
    @Volatile var metered = false
    private var resting = false

    override fun shouldContinueLoading(parameters: LoadControl.Parameters): Boolean {
        val ahead = parameters.bufferedDurationUs
        if (limited && ahead >= PRELOAD_US) return false
        resting = metered && ahead >= if (resting) METERED_MIN_US else METERED_MAX_US
        return !resting && super.shouldContinueLoading(parameters)
    }
}

/** The stream behind a constant address, asked often enough for [PreviewLoadControl]. */
internal fun previewMediaSource(stream: PreviewStream) =
    ProgressiveMediaSource.Factory(DataSource.Factory { PreviewDataSource(stream) })
        // The default asks the load control once per megabyte: far more
        // than three seconds of a small video.
        .setContinueLoadingCheckIntervalBytes(64 * 1024)
        .setLoadErrorHandlingPolicy(object : DefaultLoadErrorHandlingPolicy() {
            override fun getRetryDelayMsFor(info: LoadErrorHandlingPolicy.LoadErrorInfo): Long {
                val reason = previewFailureOf(info.exception)?.reason
                return if (reason == "io" && info.errorCount <= 2) 1000L * info.errorCount else C.TIME_UNSET
            }
        })
        .createMediaSource(MediaItem.fromUri("preview:///clip.mp4"))

internal fun previewFailureOf(error: Throwable) =
    generateSequence(error) { it.cause }.take(12).filterIsInstance<PlaybackFailure>().firstOrNull()

/** Whether a preview may read from the network now. */
internal fun previewNeedsConsent(metered: String?, approved: String?, received: Long, total: Long?) =
    metered != null && metered != approved && (total == null || received < total)

/**
 * Online playback of anonymous previews (build 195). The life cycle is that of
 * cloud playback in v1.18, but nothing of Drive is shared: neither channel,
 * session, cache nor HTTP client.
 *
 * [Session.wanted] means that the user asked for this video. Without it the
 * session reads ahead a little on a free network, and not at all on a metered
 * one.
 */
internal class PreviewPlaybackChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val textures: TextureRegistry,
    private val http: OkHttpClient = PreviewStream.client(),
) : EventChannel.StreamHandler {
    constructor(activity: Activity, engine: FlutterEngine) :
        this(activity, engine.dartExecutor.binaryMessenger, engine.renderer)

    private val cm = activity.getSystemService(ConnectivityManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val methods = MethodChannel(messenger, "easysave/preview_playback")
    private val events = EventChannel(messenger, "easysave/preview_playback/events")
    private var sink: EventChannel.EventSink? = null
    private val sessions = LinkedHashMap<Long, Session>()
    private var backgroundAt: Long? = null
    private val timeout = Runnable { if (backgroundAt != null) stopAll("timeout") }
    private val changes = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = changed()
        override fun onLost(network: Network) = changed()
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = changed()
        private fun changed() {
            main.post { sessions.values.toList().forEach { it.networkChanged() } }
        }
    }

    init {
        runCatching { cm.registerDefaultNetworkCallback(changes) }
        events.setStreamHandler(this)
        methods.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<Number>("session")?.toLong() ?: return result.error("session", null, null)
        val session = sessions[id]
        when (call.method) {
            "create" -> {
                if (backgroundAt != null) return result.error("background", null, null)
                if (session != null) return result.error("session", null, null)
                return try {
                    val next = Session(id, call)
                    sessions[id] = next
                    next.open()
                    result.success(next.surface.id())
                } catch (_: Exception) {
                    sessions.remove(id)?.release("error")
                    result.error("player", null, null)
                }
            }
            // Separate from "create", so that no event is sent before Flutter listens.
            "start" -> session?.start()
            "load" -> session?.load(call.argument<String>("approved"))
            "unload" -> session?.unload()
            "play" -> session?.play()
            "pause" -> session?.pause(if (call.argument<String>("reason") == "background") "background" else "user")
            "seek" -> call.argument<Number>("position")?.let { session?.seek(it.toLong()) }
            "volume" -> session?.volume(call.argument<Number>("volume")?.toFloat() ?: 1f)
            "loop" -> session?.player?.repeatMode =
                if (call.argument<Boolean>("loop") == true) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
            "release" -> sessions.remove(id)?.release("page")
            else -> return result.notImplemented()
        }
        result.success(null)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) { sink = events }
    override fun onCancel(arguments: Any?) { sink = null }

    fun background() {
        if (backgroundAt != null) return
        backgroundAt = SystemClock.elapsedRealtime()
        sessions.values.toList().forEach { it.pause("background") }
        main.postDelayed(timeout, 300_000L)
    }

    fun foreground() {
        main.removeCallbacks(timeout)
        val since = backgroundAt ?: return
        backgroundAt = null
        if (SystemClock.elapsedRealtime() - since >= 300_000L) stopAll("timeout")
    }

    fun trimMemory(level: Int) {
        for (session in sessions.values.toList()) {
            val state = session.trimState
            val release = state.shouldRelease(level, backgroundAt != null)
            NativeLog.i(TAG, "event=trim level=$level release=$release state=${state.name.lowercase()}")
            if (release) stop(session, "memory")
        }
    }

    private fun stopAll(reason: String) = sessions.values.toList().forEach { stop(it, reason) }

    private fun stop(session: Session, reason: String) {
        if (sessions.remove(session.id) == null) return
        sink?.success(mapOf("session" to session.id, "released" to reason))
        session.release(reason)
    }

    fun dispose() {
        runCatching { cm.unregisterNetworkCallback(changes) }
        main.removeCallbacks(timeout)
        sessions.values.toList().also { sessions.clear() }.forEach { it.release("engine") }
        worker.shutdownNow()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
    }

    private fun online(): Boolean = try {
        cm.activeNetwork?.let(cm::getNetworkCapabilities)
            ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
    } catch (_: Exception) {
        true
    }

    private inner class Session(val id: Long, call: MethodCall) : Player.Listener, Runnable {
        private val request = NativeMediaRequest(call.argument<Map<String, Any?>>("request"), "videoUrl") { code, host, field, _ ->
            NativeLog.w(TAG, "$code host=$host field=$field")
        }
        private val cache = call.argument<String>("key")?.takeIf { it.isNotEmpty() }
            ?.let { PlaybackCache.previews(activity).session("preview", it) }
        private val startAt = call.argument<Number>("position")?.toLong()?.coerceAtLeast(0L) ?: 0L
        private val muted = call.argument<Boolean>("muted") == true
        private val since = SystemClock.elapsedRealtime()
        private var started = false
        private val control = PreviewLoadControl()
        val surface: TextureRegistry.SurfaceProducer = textures.createSurfaceProducer()
        val player: ExoPlayer = ExoPlayer.Builder(activity,
            DefaultRenderersFactory(activity).setEnableDecoderFallback(true)).setLoadControl(control).build()

        /** The user asked for this video: it may load beyond the read-ahead. */
        private var wanted = call.argument<Boolean>("load") == true
        /** The user asked to see it move. */
        private var playing = false
        @Volatile private var approved: String? = null
        @Volatile private var stream: PreviewStream? = null
        private var prepared = false
        private var first = false
        private var ended = false
        private var width = 0
        private var height = 0
        private var held: String? = null
        /** Nothing is shown yet and nothing more is loaded until the user asks. */
        private var idle = false
        /** The metered network the last decision was about. */
        private var checked: String? = null
        private var ticket = 0
        private var buffers = 0
        private val live get() = sessions[id] === this
        val trimState get() = TrimState.of(!wanted || held != null, first, player.isPlaying)

        fun open() {
            surface.setSize(1, 1)
            surface.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() { if (live) player.setVideoSurface(surface.surface) }
                override fun onSurfaceCleanup() { if (live) player.clearVideoSurface() }
            })
            player.setVideoSurface(surface.surface)
            volume(if (muted) 0f else 1f)
            player.addListener(this)
        }

        fun start() {
            if (started) return
            started = true
            NativeLog.i(TAG, "event=start source=stream host=${request.diagnosticHost} wanted=$wanted")
            main.post(this)
            proceed()
        }

        fun volume(value: Float) {
            player.volume = value
            player.setAudioAttributes(AudioAttributes.DEFAULT, value > 0f)
            if (prepared) emit()
        }

        fun load(network: String?) {
            if (backgroundAt != null) return hold(idle = true)
            if (network != null) approved = network
            wanted = true
            proceed()
        }

        fun play() {
            if (backgroundAt != null) return emit()
            wanted = true
            playing = true
            proceed()
        }

        /** Back to reading ahead only, before anything was shown. */
        fun unload() {
            wanted = false
            playing = false
            proceed()
        }

        fun pause(reason: String) {
            if (!wanted && reason != "background") return
            ticket++
            wanted = false
            playing = false
            // As with cloud playback, consent ends with the app or the video.
            if (reason == "background" || reason == "ended") approved = null
            stream?.pause()
            player.pause()
            NativeLog.i(TAG, "event=pause source=stream reason=$reason")
            if (!first) hold(idle = true) else emit()
        }

        fun seek(position: Long) {
            if (!prepared || player.duration <= 0) return
            ended = false
            player.seekTo(position.coerceIn(0L, player.duration))
            emit()
        }

        /**
         * Decides off the main thread whether the network may be used, then
         * plays, reads ahead, or asks. Only the newest decision counts.
         */
        private fun proceed() {
            if (!live) return
            val turn = ++ticket
            val asked = wanted
            worker.execute {
                val metered = NetworkStatusChannel.meteredId(activity)
                val (received, whole) = runCatching { cache?.coverage() }.getOrNull() ?: (0L to null)
                var error: PlaybackFailure? = null
                val source = stream ?: PreviewStream(request, http, cache, ::admit, whole ?: 0L,
                    onStarved = { main.post { if (live && !wanted && !first) hold(idle = true) } },
                    onSize = { NativeLog.i(TAG, "event=file source=stream sizeBytes=$it") },
                ).also { stream = it }
                // A complete copy on disk is checked before it counts as one.
                val complete = whole != null && received >= whole &&
                    runCatching { cache?.complete(whole) }.getOrNull() == true
                val blocked = previewNeedsConsent(metered, approved, if (complete) received else 0L, whole)
                if (blocked && asked) {
                    // The question names the size. This one byte is all it costs.
                    try {
                        source.probe()
                    } catch (e: PlaybackFailure) {
                        error = e
                    } catch (_: NativeMediaRequest.Rejected) {
                        error = PlaybackFailure("policy")
                    } catch (_: Exception) {
                        // Ask without a size; a real failure shows up later.
                    }
                }
                main.post {
                    if (!live) return@post source.cancel()
                    if (turn != ticket) return@post
                    checked = metered
                    val failure = error
                    when {
                        failure != null -> fail(failure.reason, failure.status)
                        blocked && !asked -> { stop(source); if (!first) hold(idle = true) }
                        blocked -> { stop(source); hold(metered = metered, received = received, total = source.size) }
                        else -> go(source)
                    }
                }
            }
        }

        private fun economize(source: PreviewStream?, metered: Boolean) {
            control.metered = metered
            source?.economical = metered
        }

        private fun stop(source: PreviewStream) {
            source.pause()
            player.pause()
        }

        private fun go(source: PreviewStream) {
            held = null
            idle = false
            control.limited = !wanted
            economize(source, checked != null)
            if (wanted) source.play() else source.preload()
            if (!prepared) {
                prepared = true
                player.setMediaSource(previewMediaSource(source), startAt)
                player.prepare()
            } else if (player.playbackState == Player.STATE_IDLE) {
                player.prepare()
            }
            if (playing) {
                if (ended) player.seekTo(0L)
                ended = false
                player.play()
            }
            emit()
        }

        /** Every request passes here, on the loader's thread. */
        private fun admit() {
            val metered = NetworkStatusChannel.meteredId(activity)
            if (metered != null && metered != approved) throw PlaybackFailure("metered")
            economize(stream, metered != null)
        }

        fun networkChanged() {
            if (!live) return
            val waiting = held
            worker.execute {
                val metered = NetworkStatusChannel.meteredId(activity)
                val online = online()
                main.post {
                    if (!live || waiting != held) return@post
                    val foreign = metered != null && metered != approved
                    if (online) economize(stream, metered != null)
                    when {
                        // [admit] keeps guarding a network that was decided on already.
                        foreign && (metered != checked || waiting == OFFLINE) -> {
                            stream?.let(::stop)
                            proceed()
                        }
                        // Lost and found again: a free network needs no question.
                        waiting == OFFLINE && online && wanted -> proceed()
                    }
                }
            }
        }

        private fun hold(idle: Boolean = false, metered: String? = null, received: Long = 0, total: Long = 0) {
            this.idle = idle
            held = if (idle) null else metered ?: OFFLINE
            // Near the end of a long video less is left than is missing on disk.
            val ahead = if (first && total > 0) total - (stream?.position ?: 0L) else Long.MAX_VALUE
            val left = if (total > 0) minOf(total - received, ahead).coerceAtLeast(0L) else 0L
            val reason = if (idle) "idle" else if (metered != null) "metered" else "offline"
            NativeLog.i(TAG, "event=hold source=stream reason=$reason bytes=$received total=$total left=$left")
            sink?.success(mapOf("session" to id, "hold" to reason, "network" to metered,
                "received" to (if (total > 0) total - left else received), "total" to total.takeIf { it > 0 },
                "idleMetered" to (idle && NetworkStatusChannel.meteredId(activity) != null)))
            emit()
        }

        override fun run() {
            if (!live) return
            if (first) emit()
            main.postDelayed(this, 250)
        }

        private fun emit(error: String? = null) {
            if (!live) return
            sink?.success(mapOf(
                "session" to id, "first" to first, "width" to width, "height" to height,
                "position" to player.currentPosition, "duration" to player.duration.coerceAtLeast(0L),
                "playing" to (playing && held == null),
                "waiting" to (held != null || idle),
                "buffering" to (player.playbackState == Player.STATE_BUFFERING),
                "buffered" to player.bufferedPosition, "volume" to player.volume.toDouble(),
                "ended" to ended, "error" to error,
            ))
        }

        private fun fail(reason: String, status: Int = 0) {
            if (!live) return
            NativeLog.w(TAG, "event=error source=stream type=$reason status=$status first=$first")
            emit(reason)
            sessions.remove(id)
            release("error")
        }

        override fun onPlayerError(error: PlaybackException) {
            if (!live) return
            val cause = previewFailureOf(error)
            when (cause?.reason) {
                "cancelled" -> Unit
                "metered" -> proceed()
                // A socket often breaks before the system reports the lost network.
                "io" -> {
                    val turn = ++ticket
                    main.postDelayed({
                        if (!live || turn != ticket) return@postDelayed
                        val metered = NetworkStatusChannel.meteredId(activity)
                        when {
                            metered != null && metered != approved -> proceed()
                            !online() && wanted -> hold()
                            else -> fail("io", cause.status)
                        }
                    }, 1000L)
                }
                null -> fail(if (error.errorCode in 3000..3999) "format" else "decoder")
                else -> fail(cause.reason, cause.status)
            }
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            // Another app took the audio focus.
            if (!playWhenReady && playing && reason != Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST) pause("player")
        }

        override fun onRenderedFirstFrame() {
            if (first || !live || width <= 0) return
            first = true
            NativeLog.i(TAG, "event=first_frame source=stream elapsedMs=${SystemClock.elapsedRealtime() - since} " +
                "networkBytes=${stream?.networkBytes ?: 0} wanted=$wanted")
            emit()
        }

        override fun onVideoSizeChanged(size: VideoSize) {
            if (!live || size.width <= 0 || size.height <= 0) return
            surface.setSize(size.width, size.height)
            width = (size.width * size.pixelWidthHeightRatio).toInt().coerceAtLeast(1)
            height = size.height
            emit()
        }

        override fun onPlaybackStateChanged(state: Int) {
            if (!live) return
            if (state == Player.STATE_BUFFERING && first) buffers++
            if (state == Player.STATE_ENDED && player.repeatMode == Player.REPEAT_MODE_OFF) {
                ended = true
                pause("ended")
            }
            emit()
        }

        fun release(reason: String) {
            ticket++
            main.removeCallbacks(this)
            stream?.cancel()
            player.removeListener(this)
            player.clearVideoSurface()
            player.release()
            surface.release()
            NativeLog.i(TAG, "event=release source=stream reason=$reason buffers=$buffers " +
                "networkBytes=${stream?.networkBytes ?: 0} elapsedMs=${SystemClock.elapsedRealtime() - since}")
        }
    }

    private companion object {
        const val TAG = "PreviewPlayer"
        const val OFFLINE = "offline"
    }
}
