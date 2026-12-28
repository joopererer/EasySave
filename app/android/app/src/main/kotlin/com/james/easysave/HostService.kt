package com.james.easysave

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Gravity
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * v1.6 background host. Owns the single background FlutterEngine that runs the
 * real parser and DownloadManager (no second implementation), started from a
 * foreground service with no Activity.
 *
 * Engine lifecycle: kept alive while a task is running or the selection panel
 * is open; destroyed together with the service after [IDLE_TIMEOUT_MS] of
 * inactivity. The bubble itself is native and does not depend on the engine.
 */
class HostService : Service() {
    companion object {
        const val TAG = "V16HOST"
        const val CHANNEL_ID = "easysave_host"
        const val ERROR_CHANNEL_ID = "easysave_errors"
        const val NOTIF_ID = 9010

        @Volatile
        var instance: HostService? = null
            private set

        fun dismissParsingNotification(context: Context) {
            try {
                instance?.let { svc ->
                    svc.disarmParseStallWatchdog()
                    svc.stopForegroundCompat()
                }
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
                nm.cancel(NOTIF_ID)
            } catch (_: Throwable) {
            }
        }
        const val ACTION_SUBMIT = "com.james.easysave.action.SUBMIT"
        const val ACTION_HISTORY_CHANGED = "com.james.easysave.action.HISTORY_CHANGED"
        const val EXTRA_URLS = "urls"
        const val EXTRA_URL = "url"
        const val EXTRA_TEXT = "text"
        const val EXTRA_MODE = "mode"
        const val EXTRA_SOURCE = "source"
        const val EXTRA_HINT = "hint"
        const val EXTRA_ERROR_URL = "easy_err_url"
        const val EXTRA_ERROR_CODE = "easy_err_code"
        const val EXTRA_ERROR_MESSAGE = "easy_err_message"
        private const val IDLE_TIMEOUT_MS = 60_000L
        internal const val PARSE_STALL_TIMEOUT_MS = 30_000L
        private const val ERROR_NOTIF_ID = 9011

        /**
         * Start the host and enqueue a task. Must be called while the caller is
         * in the foreground (the bubble entry has the overlay permission; the
         * tile call this from a transparent Activity).
         */
        fun submit(context: Context, urls: List<String>, mode: String, source: String) {
            val intent = Intent(context, HostService::class.java).apply {
                action = ACTION_SUBMIT
                putStringArrayListExtra(EXTRA_URLS, ArrayList(urls))
                putExtra(EXTRA_MODE, mode)
                putExtra(EXTRA_SOURCE, source)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        /** Same as [submit] but passes free text (share sheet / selected text). */
        fun submitText(
            context: Context,
            text: String,
            mode: String,
            source: String,
            emptyHint: String? = null,
        ) {
            val intent = Intent(context, HostService::class.java).apply {
                action = ACTION_SUBMIT
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_MODE, mode)
                putExtra(EXTRA_SOURCE, source)
                if (emptyHint != null) putExtra(EXTRA_HINT, emptyHint)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        @Volatile
        private var selectActivityRef: java.lang.ref.WeakReference<android.app.Activity>? = null

        /**
         * Register the transparent Activity that hosts the select panel.
         * Stored statically so registration succeeds even when [HostService]
         * has not been created yet (cold-start share flow).
         */
        fun setSelectActivity(activity: android.app.Activity?) {
            selectActivityRef = activity?.let { java.lang.ref.WeakReference(it) }
        }

        /**
         * Clear the registered select Activity only if it matches [activity],
         * so a finishing older instance cannot clobber a newer one.
         */
        fun clearSelectActivity(activity: android.app.Activity) {
            if (selectActivityRef?.get() === activity) {
                selectActivityRef = null
            }
        }

        internal fun currentSelectActivity(): android.app.Activity? {
            return selectActivityRef?.get()?.takeIf { !it.isFinishing && !it.isDestroyed }
        }

        /**
         * Send a select result back to the Dart engine (used when the user
         * presses back on the select Activity before picking anything).
         */
        fun notifySelectResult(indices: List<Int>?) {
            val svc = instance ?: return
            svc.handler.post {
                val payload: Any? = indices?.let { mapOf("indices" to it.map { i -> i as Any }) }
                svc.channel?.invokeMethod("selectResult", payload)
            }
        }
    }

    internal enum class EngineState {
        NONE,
        STARTING,
        READY,
        RELEASING,
    }

    internal interface TestEngineHandle {
        fun sendSubmit(task: Map<String, Any?>)
        fun destroy()
    }

    internal var testEngineFactory: ((MethodChannel.MethodCallHandler) -> TestEngineHandle)? = null
    internal var testEngineHandle: TestEngineHandle? = null

    internal fun currentEngineStateForTesting(): EngineState = engineState
    internal fun pendingCountForTesting(): Int = pending.size
    internal fun triggerIdleForTesting() = idleRunnable.run()
    internal fun simulateReleasingDuringActionForTesting(action: () -> Unit) {
        engineState = EngineState.RELEASING
        action()
        engineState = EngineState.NONE
        if (rebuildAfterRelease) {
            rebuildAfterRelease = false
            ensureEngine()
        }
    }

    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var engineState = EngineState.NONE
    private var engineStartElapsedMs = 0L
    private var rebuildAfterRelease = false
    private var parseStartedForActiveRequest = false
    private var panelView: SelectPanelView? = null
    val isPanelShown: Boolean get() = panelView != null
    private var panelHostActivity: android.app.Activity? = null
    private val pending = ArrayDeque<Map<String, Any?>>()
    private val handler = Handler(Looper.getMainLooper())
    private val idleRunnable = Runnable {
        NativeLog.i(TAG, "Idle ${IDLE_TIMEOUT_MS}ms reached → destroy engine + stopSelf")
        releaseEngine(reason = "idle_timeout", stopService = true)
    }
    private val parseStallRunnable = Runnable {
        if (parseStartedForActiveRequest) return@Runnable
        val stateAtStall = engineState
        NativeLog.w(TAG, "parse_stalled engineState=$stateAtStall timeoutMs=$PARSE_STALL_TIMEOUT_MS")
        showErrorNotification(
            url = null,
            code = "PARSE_STALLED",
            message = "解析失败，点按重试",
        )
        unmountSelectPanel()
        releaseEngine(reason = "parse_stalled", stopService = false)
        ensureEngine()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        instance = this
        if (intent == null || intent.action != ACTION_SUBMIT) {
            NativeLog.i(
                TAG,
                "start_command ignored intent=${intent?.action ?: "null"} engine_state=$engineState pending=${pending.size}",
            )
            if (engineState == EngineState.NONE && pending.isEmpty()) {
                stopForegroundCompat()
                stopSelf()
            }
            return START_NOT_STICKY
        }

        val urls = intent.getStringArrayListExtra(EXTRA_URLS)
            ?: intent.getStringExtra(EXTRA_URL)?.let { arrayListOf(it) }
            ?: arrayListOf()
        val text = intent.getStringExtra(EXTRA_TEXT)
        val mode = intent.getStringExtra(EXTRA_MODE) ?: "all"
        val source = intent.getStringExtra(EXTRA_SOURCE) ?: "background"

        NativeLog.i(
            TAG,
            "request_received mode=$mode source=$source urls=${urls.size} hasText=${!text.isNullOrBlank()} engine_state=$engineState",
        )

        startForegroundCompat()
        ensureEngine()
        resetIdleTimer()

        val task = mutableMapOf<String, Any?>(
            "urls" to urls,
            "text" to text,
            "hint" to intent.getStringExtra(EXTRA_HINT),
            "mode" to mode,
            "source" to source,
        )
        enqueue(task)
        return START_NOT_STICKY
    }

    private fun enqueue(task: Map<String, Any?>) {
        val ch = channel
        val testHandle = testEngineHandle
        if (engineState == EngineState.READY && (ch != null || testHandle != null)) {
            dispatchTask(ch, testHandle, task)
        } else {
            pending.addLast(task)
            NativeLog.i(TAG, "request_queued engine_state=$engineState pending=${pending.size}")
        }
    }

    private fun dispatchTask(ch: MethodChannel?, testHandle: TestEngineHandle?, task: Map<String, Any?>) {
        parseStartedForActiveRequest = false
        armParseStallWatchdog()
        NativeLog.i(
            TAG,
            "request_dispatched_to_dart mode=${task["mode"]} source=${task["source"]} engine_state=$engineState",
        )
        if (testHandle != null) {
            testHandle.sendSubmit(task)
        } else {
            ch?.invokeMethod("submit", task)
        }
    }

    private fun armParseStallWatchdog() {
        handler.removeCallbacks(parseStallRunnable)
        handler.postDelayed(parseStallRunnable, PARSE_STALL_TIMEOUT_MS)
    }

    private fun disarmParseStallWatchdog() {
        handler.removeCallbacks(parseStallRunnable)
    }

    private fun ensureEngine() {
        when (engineState) {
            EngineState.STARTING, EngineState.READY -> return
            EngineState.RELEASING -> {
                rebuildAfterRelease = true
                NativeLog.i(TAG, "ensureEngine deferred while engine_state=RELEASING")
                return
            }
            EngineState.NONE -> Unit
        }
        try {
            engineState = EngineState.STARTING
            engineStartElapsedMs = SystemClock.elapsedRealtime()
            NativeLog.i(TAG, "engine_state=STARTING")

            val factory = testEngineFactory
            if (factory != null) {
                val handlerAdapter = MethodChannel.MethodCallHandler { call, result ->
                    handleDartCall(call, result)
                }
                testEngineHandle = factory(handlerAdapter)
                NativeLog.i(TAG, "FlutterEngine.executeDartEntrypoint(backgroundMain) called [test]")
                return
            }

            val loader = FlutterInjector.instance().flutterLoader()
            try {
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)
            } catch (e: Exception) {
                NativeLog.i(TAG, "FlutterLoader init skipped: ${e.message}")
            }

            val e = FlutterEngine(applicationContext, null, true)
            // Every channel is registered on **this** engine, every time: a
            // rebuilt engine must not depend on something the first engine did
            // (build 55: the task stopped right after `submit`).
            NativeChannels.registerShared(
                applicationContext, e.dartExecutor.binaryMessenger, background = true
            )
            com.james.easysave.drive.DriveUploadChannels.register(applicationContext, e.dartExecutor.binaryMessenger)
            SafStorageBridge.register(applicationContext, e.dartExecutor.binaryMessenger)
            MediaStoreBridge.register(applicationContext, e.dartExecutor.binaryMessenger)
            NativeLog.i(TAG, "native channels registered (new engine)")
            engine = e
            val ch = MethodChannel(e.dartExecutor.binaryMessenger, "easysave/bgtask")
            channel = ch
            ch.setMethodCallHandler { call, result ->
                handleDartCall(call, result)
            }
            e.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "backgroundMain")
            )
            NativeLog.i(TAG, "FlutterEngine.executeDartEntrypoint(backgroundMain) called")
        } catch (e: Exception) {
            engineState = EngineState.NONE
            engine = null
            channel = null
            testEngineHandle = null
            disarmParseStallWatchdog()
            NativeLog.e(TAG, "ensureEngine FAILED: $e", e)
            updateNotification("后台引擎启动失败: ${e.message}")
            stopSelf()
        }
    }

    private fun handleDartCall(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ready" -> {
                engineState = EngineState.READY
                val readyElapsedMs = SystemClock.elapsedRealtime() - engineStartElapsedMs
                NativeLog.i(TAG, "BG engine ready elapsed_ms=$readyElapsedMs pending=${pending.size}")
                while (pending.isNotEmpty()) {
                    dispatchTask(channel, testEngineHandle, pending.removeFirst())
                }
                resetIdleTimer()
                result.success(null)
            }
                    "parseStarted" -> {
                        val args = call.arguments as? Map<*, *>
                        val source = args?.get("source") as? String ?: "unknown"
                        parseStartedForActiveRequest = true
                        disarmParseStallWatchdog()
                        NativeLog.i(TAG, "parse_started source=$source engine_state=$engineState")
                        result.success(null)
                    }
                    "parseFinished" -> {
                        val args = call.arguments as? Map<*, *>
                        val outcome = args?.get("result") as? String ?: "unknown"
                        val elapsedMs = (args?.get("elapsedMs") as? Number)?.toLong() ?: -1L
                        disarmParseStallWatchdog()
                        NativeLog.i(TAG, "parse_finished result=$outcome elapsed_ms=$elapsedMs engine_state=$engineState")
                        result.success(null)
                    }
                    "log" -> {
                        // The message comes from Dart; scrub it again here so a
                        // URL with query parameters can never reach logcat.
                        val msg = call.arguments as? String ?: ""
                        NativeLog.i(TAG, LogSanitizer.scrub(msg))
                        result.success(null)
                    }
                    "notify" -> {
                        val text = call.arguments as? String ?: ""
                        if (text.contains("解析中") && !parseStartedForActiveRequest) {
                            armParseStallWatchdog()
                        }
                        updateNotification(text)
                        result.success(null)
                    }
                    "error" -> {
                        disarmParseStallWatchdog()
                        val args = call.arguments as? Map<*, *>
                        val code = (args?.get("code") as? String) ?: "INVALID_PAGE"
                        NativeLog.w(TAG, "parse_finished result=error code=$code engine_state=$engineState")
                        showErrorNotification(
                            args?.get("url") as? String,
                            code,
                            args?.get("message") as? String,
                        )
                        unmountSelectPanel()
                        result.success(null)
                    }
                    "historyChanged" -> {
                        // Tell the running main UI to refresh its history page.
                        sendBroadcast(
                            Intent(ACTION_HISTORY_CHANGED).setPackage(packageName)
                        )
                        result.success(null)
                    }
                    "openApp" -> {
                        openApp()
                        result.success(null)
                    }
                    "toast" -> {
                        val msg = call.arguments as? String ?: ""
                        handler.post {
                            android.widget.Toast.makeText(
                                applicationContext, msg, android.widget.Toast.LENGTH_SHORT
                            ).show()
                        }
                        result.success(null)
                    }
                    "tile" -> {
                        val args = call.arguments as? Map<*, *>
                        EasySaveTileService.pushState(
                            this,
                            args?.get("active") as? Boolean ?: false,
                            args?.get("subtitle") as? String,
                        )
                        result.success(null)
                    }
                    "bubble" -> {
                        val a = call.arguments as? Map<*, *>
                        OverlayService.updateState(
                            a?.get("active") as? Boolean ?: false,
                            (a?.get("done") as? Number)?.toInt() ?: 0,
                            (a?.get("total") as? Number)?.toInt() ?: 0,
                            a?.get("label") as? String,
                            a?.get("error") as? Boolean ?: false,
                            a?.get("url") as? String,
                            a?.get("code") as? String,
                            a?.get("message") as? String,
                        )
                        result.success(null)
                    }
                    "clipboard" -> {
                        val text = call.arguments as? String ?: ""
                        handler.post {
                            try {
                                val cm = getSystemService(Context.CLIPBOARD_SERVICE)
                                    as android.content.ClipboardManager
                                cm.setPrimaryClip(
                                    android.content.ClipData.newPlainText("EasySave", text)
                                )
                            } catch (e: Exception) {
                                NativeLog.e(TAG, "setClipboard failed: $e")
                            }
                        }
                        result.success(null)
                    }
                    "showSelectPanel" -> {
                        val args = call.arguments as? Map<*, *>
                        val items = args?.get("items") as? List<Any?> ?: emptyList()
                        val stickyPreview = args?.get("stickyPreview") as? Boolean ?: false
                        val postUrl = args?.get("postUrl") as? String
                        val title = args?.get("postTitle") as? String
                        val label = args?.get("aiLabel") as? Map<*, *>
                        val recent = args?.get("recentTags") as? List<*>
                        if (args?.get("tagsOnly") == true) {
                            showSelectPanel(items, stickyPreview, postUrl, title, label, recent.orEmpty(), tagsOnly = true)
                        } else if (recent.isNullOrEmpty()) {
                            showSelectPanel(items, stickyPreview, postUrl, title, label)
                        } else {
                            showSelectPanel(items, stickyPreview, postUrl, title, label, recent)
                        }
                        result.success(null)
                    }
                    "retrySelectPanel" -> {
                        panelView?.allowSelectionRetry()
                        result.success(panelView != null)
                    }
                    "unmountSelectPanel" -> {
                        unmountSelectPanel()
                        result.success(null)
                    }
                    "keepAlive" -> {
                        resetIdleTimer()
                        result.success(null)
                    }
                    "idle" -> {
                        resetIdleTimer()
                        unmountSelectPanel()
                        result.success(null)
                    }
                    "stop" -> {
                        releaseEngine(reason = "stop_command", stopService = true)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
    }

    private fun resetIdleTimer() {
        handler.removeCallbacks(idleRunnable)
        handler.postDelayed(idleRunnable, IDLE_TIMEOUT_MS)
    }

    /// Show the native "选择下载" panel. When a select Activity is registered
    /// (ShareToChooseActivity), the panel is mounted to that Activity's window
    /// — no SYSTEM_ALERT_WINDOW required. Otherwise it falls back to a
    /// TYPE_APPLICATION_OVERLAY window (bubble path).
    // Keep the five-argument signature for callers without recent tags and
    // preview tests using reflection. Both paths use the same window setup.
    private fun showSelectPanel(items: List<Any?>, stickyPreview: Boolean = false, postUrl: String? = null,
        postTitle: String? = null, aiLabel: Map<*, *>? = null) =
        showSelectPanel(items, stickyPreview, postUrl, postTitle, aiLabel, emptyList<Any>())

    private fun showSelectPanel(items: List<Any?>, stickyPreview: Boolean, postUrl: String?,
        postTitle: String?, aiLabel: Map<*, *>?, recentTags: List<*>, tagsOnly: Boolean = false) {
        handler.post {
            removePanelViewOnly()
            try {
                val act = currentSelectActivity()
                val panelContext: Context = act ?: this
                val panel = SelectPanelView(panelContext, stickyPreview = stickyPreview,
                    onPolicyRejected = { code, host, field, shape ->
                        handler.post {
                            channel?.invokeMethod("mediaPolicyRejected", mapOf("code" to code, "host" to host, "field" to field, "shape" to shape))
                        }
                    },
                    onRequestPreviewHd = { idx, cb ->
                        handler.post {
                            val ch = channel
                            if (ch == null) {
                                cb(null)
                            } else {
                                ch.invokeMethod("loadPreviewHd", mapOf("index" to idx), object : MethodChannel.Result {
                                    override fun success(res: Any?) = cb(res as? String)
                                    override fun error(code: String, msg: String?, details: Any?) = cb(null)
                                    override fun notImplemented() = cb(null)
                                })
                            }
                        }
                    },
                    onHdDecodeFailed = { idx, path ->
                        channel?.invokeMethod("previewHdDecodeFailed", mapOf("index" to idx, "path" to path))
                    },
                    onCancelPreviewHd = { idx ->
                        handler.post {
                            channel?.invokeMethod("cancelPreviewHd", idx?.let { mapOf("index" to it) })
                        }
                    },
                    onOpenPreview = {
                        if (!postUrl.isNullOrBlank()) {
                            val intent = Intent(this, MainActivity::class.java).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                                putExtra(MainActivity.EXTRA_OPEN_URL, postUrl)
                            }
                            try {
                                startActivity(intent)
                                unmountSelectPanel()
                                channel?.invokeMethod("selectResult", null)
                            } catch (error: android.content.ActivityNotFoundException) {
                                NativeLog.e(TAG, "open preview failed: activity unavailable")
                                android.widget.Toast.makeText(this, "无法打开 App，请重试", android.widget.Toast.LENGTH_SHORT).show()
                            } catch (error: SecurityException) {
                                NativeLog.e(TAG, "open preview failed: permission denied")
                                android.widget.Toast.makeText(this, "无法打开 App，请重试", android.widget.Toast.LENGTH_SHORT).show()
                            }
                        }
                    }) { picked ->
                    val ids = panelView?.selectedTagIds.orEmpty()
                    if (picked != null) NativeLog.i(TAG, "SELECT submit selected_tags=${ids.size}")
                    // Keep the draft and Activity alive until Dart accepts the batch.
                    if (picked == null || ids.isEmpty()) unmountSelectPanel()
                    val payload = picked?.let { mapOf("indices" to it, "tagIds" to ids) }
                    channel?.invokeMethod("selectResult", payload)
                }
                if (act != null) {
                    val params = WindowManager.LayoutParams(
                        WindowManager.LayoutParams.MATCH_PARENT,
                        WindowManager.LayoutParams.MATCH_PARENT,
                        WindowManager.LayoutParams.TYPE_APPLICATION,
                        0,
                        PixelFormat.TRANSLUCENT,
                    ).apply {
                        gravity = Gravity.TOP or Gravity.START
                        softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
                    }
                    act.windowManager.addView(panel, params)
                    panelHostActivity = act
                } else {
                    val overlayType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                    } else {
                        @Suppress("DEPRECATION")
                        WindowManager.LayoutParams.TYPE_PHONE
                    }
                    val params = WindowManager.LayoutParams(
                        WindowManager.LayoutParams.MATCH_PARENT,
                        WindowManager.LayoutParams.MATCH_PARENT,
                        overlayType,
                        WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                        PixelFormat.TRANSLUCENT
                    ).apply {
                        gravity = Gravity.TOP or Gravity.START
                        softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
                    }
                    (getSystemService(WINDOW_SERVICE) as WindowManager).addView(panel, params)
                    panelHostActivity = null
                }
                panelView = panel
                panel.setPostMetadata(postTitle, aiLabel)
                panel.setRecentTags(orderedRecentTags(recentTags))
                if (tagsOnly) panel.showTagsOnly() else panel.setItems(items)
            } catch (e: Exception) {
                NativeLog.e(TAG, "showSelectPanel failed: $e")
                unmountSelectPanel()
                channel?.invokeMethod("selectResult", null)
            }
        }
    }

    private fun removePanelViewOnly() {
        val p = panelView ?: return
        panelView = null
        val hostAct = panelHostActivity
        panelHostActivity = null
        try {
            if (hostAct != null) {
                hostAct.windowManager.removeView(p)
            } else {
                (getSystemService(WINDOW_SERVICE) as WindowManager).removeView(p)
            }
        } catch (_: Exception) {
        }
        p.release()
    }

    private fun finishSelectActivity() {
        val act = currentSelectActivity() ?: return
        clearSelectActivity(act)
        if (act is ShareToChooseActivity) {
            act.finishFromSelect()
        } else {
            act.finish()
        }
    }

    private fun unmountSelectPanel() {
        removePanelViewOnly()
        finishSelectActivity()
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION") stopForeground(true)
        }
    }

    private fun releaseEngine(reason: String = "unspecified", stopService: Boolean = true) {
        if (engineState == EngineState.RELEASING) {
            NativeLog.i(TAG, "releaseEngine skipped (already RELEASING) reason=$reason")
            return
        }
        NativeLog.i(TAG, "engine_release reason=$reason engine_state=$engineState pending=${pending.size}")
        engineState = EngineState.RELEASING
        handler.removeCallbacks(idleRunnable)
        disarmParseStallWatchdog()
        parseStartedForActiveRequest = false
        unmountSelectPanel()
        try {
            testEngineHandle?.destroy()
            channel?.setMethodCallHandler(null)
            engine?.let {
                SharedPreviewBridge.detach(it.dartExecutor.binaryMessenger)
                NetworkStatusChannel.detach(it.dartExecutor.binaryMessenger)
            } ?: NetworkStatusChannel.detach()
            engine?.destroy()
        } catch (_: Exception) {
        }
        engine = null
        channel = null
        testEngineHandle = null
        engineState = EngineState.NONE
        // Never leave the tile stuck in an active state after teardown.
        EasySaveTileService.pushState(this, false, null)
        if (rebuildAfterRelease || (!stopService && pending.isNotEmpty())) {
            rebuildAfterRelease = false
            NativeLog.i(TAG, "rebuilding engine after release pending=${pending.size}")
            ensureEngine()
            return
        }
        if (stopService) {
            pending.clear()
            stopForegroundCompat()
            stopSelf()
        }
    }

    private fun contentIntent(): PendingIntent {
        val intent = packageManager.getLaunchIntentForPackage(packageName)
            ?: Intent(this, MainActivity::class.java)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        else
            PendingIntent.FLAG_UPDATE_CURRENT
        return PendingIntent.getActivity(this, 0, intent, flags)
    }

    private fun openApp() {
        try {
            val intent = packageManager.getLaunchIntentForPackage(packageName)
                ?: Intent(this, MainActivity::class.java)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            startActivity(intent)
        } catch (e: Exception) {
            NativeLog.e(TAG, "openApp failed: $e")
        }
    }

    private fun startForegroundCompat() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "EasySave 后台任务", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val notif = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("EasySave 后台任务")
            .setContentText("准备中…")
            .setSmallIcon(R.drawable.ic_stat_easysave)
            .setContentIntent(contentIntent())
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceCompat.startForeground(
                this, NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun updateNotification(text: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notif = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("EasySave 后台任务")
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setSmallIcon(R.drawable.ic_stat_easysave)
            .setContentIntent(contentIntent())
            .setOngoing(true)
            .build()
        nm.notify(NOTIF_ID, notif)
    }

    /// Error notification whose tap opens the app on the same error page as a
    /// manual parse (carries url + code + message). Uses a dedicated
    /// high-importance channel so it is not folded behind the ongoing
    /// foreground notification, and also refreshes the foreground
    /// notification so it no longer reads "准备中…".
    private fun showErrorNotification(url: String?, code: String, message: String?) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(
                    ERROR_CHANNEL_ID, "EasySave 解析失败", NotificationManager.IMPORTANCE_HIGH
                )
            )
        }
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
            putExtra(EXTRA_ERROR_URL, url)
            putExtra(EXTRA_ERROR_CODE, code)
            putExtra(EXTRA_ERROR_MESSAGE, message)
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        else
            PendingIntent.FLAG_UPDATE_CURRENT
        val pi = PendingIntent.getActivity(this, 7001, intent, flags)
        val safeMessage = message?.takeIf { msg ->
            msg.isNotBlank() &&
                !msg.contains("Exception") &&
                !msg.contains("Error") &&
                !msg.contains("Bad state")
        }
        val body = if (code == "LOGIN_REQUIRED") {
            safeMessage ?: "可能需要登录后重试"
        } else {
            safeMessage ?: "解析失败，请重试"
        }
        val big = if (url.isNullOrBlank()) body else "$body\n$url"
        val err = NotificationCompat.Builder(this, ERROR_CHANNEL_ID)
            .setContentTitle("EasySave 解析失败")
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(big))
            .setSmallIcon(R.drawable.ic_stat_easysave)
            .setContentIntent(pi)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .build()
        nm.notify(ERROR_NOTIF_ID, err)

        // Replace the "准备中…" foreground notification so the visible one is
        // accurate until the service stops.
        val fg = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("EasySave 解析失败")
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(big))
            .setSmallIcon(R.drawable.ic_stat_easysave)
            .setContentIntent(pi)
            .setOngoing(true)
            .build()
        nm.notify(NOTIF_ID, fg)
    }

    override fun onDestroy() {
        instance = null
        releaseEngine(reason = "on_destroy", stopService = false)
        super.onDestroy()
    }
}
