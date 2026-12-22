package com.james.easysave.drive

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import com.james.easysave.transfer.AndroidNetworkCapabilityChecker
import com.james.easysave.transfer.TransferService
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/**
 * MethodChannel + EventChannel bridge and TransferService runner for Google Drive (P1-0 / P1-1).
 */
object DrivePrototypeBridge {
    const val METHOD_CHANNEL_NAME = "easysave/drive_prototype"
    const val EVENT_CHANNEL_NAME = "easysave/drive_prototype/events"
    const val AUTH_REQUEST_CODE = 50091

    const val ACTION_DRIVE_UPLOAD = "com.james.easysave.drive.action.UPLOAD"
    const val ACTION_DRIVE_BG_TOKEN_TEST = "com.james.easysave.drive.action.BG_TOKEN_TEST"

    private const val EXTRA_UPLOAD_ID = "drive_upload_id"
    private const val EXTRA_FILE_PATH = "drive_file_path"
    private const val EXTRA_FILE_NAME = "drive_file_name"
    private const val EXTRA_MIME_TYPE = "drive_mime_type"
    private const val EXTRA_ASSET_ID = "drive_asset_id"
    private const val EXTRA_SLOW_MODE = "drive_slow_mode"
    private const val EXTRA_DELAY_MS = "drive_delay_ms"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val eventSinks = CopyOnWriteArrayList<EventChannel.EventSink>()

    @Volatile
    private var networkWaiter: CompletableDeferred<Unit>? = null
    private val waiterLock = Any()

    private var pendingAuthResult: MethodChannel.Result? = null
    private var pendingConnectStep: Boolean = false

    fun onNetworkChanged(isAvailable: Boolean) {
        if (isAvailable) {
            synchronized(waiterLock) {
                networkWaiter?.complete(Unit)
                networkWaiter = null
            }
        }
    }

    private suspend fun waitForNetwork(checker: AndroidNetworkCapabilityChecker) {
        if (checker.isDefaultNetworkValidated()) return
        val deferred = synchronized(waiterLock) {
            if (checker.isDefaultNetworkValidated()) return
            networkWaiter ?: CompletableDeferred<Unit>().also { networkWaiter = it }
        }
        deferred.await()
    }

    fun register(activity: Activity, messenger: BinaryMessenger) {
        val appContext = activity.applicationContext
        MethodChannel(messenger, METHOD_CHANNEL_NAME).setMethodCallHandler { call, result ->
            handleMethodCall(activity, appContext, call, result)
        }
        EventChannel(messenger, EVENT_CHANNEL_NAME).setStreamHandler(object : EventChannel.StreamHandler {
            private var sink: EventChannel.EventSink? = null
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                if (events != null) {
                    sink = events
                    eventSinks.add(events)
                }
            }

            override fun onCancel(arguments: Any?) {
                sink?.let { eventSinks.remove(it) }
                sink = null
            }
        })
    }

    /** Stored connection state only, for an engine without an Activity. */
    fun registerAuthState(context: Context, messenger: BinaryMessenger) {
        val auth = DriveAuthManager.getInstance(context.applicationContext)
        MethodChannel(messenger, METHOD_CHANNEL_NAME).setMethodCallHandler { call, result ->
            if (call.method == "getAuthState") result.success(authState(auth))
            else result.notImplemented()
        }
    }

    private fun authState(auth: DriveAuthManager): Map<String, Any?> = mapOf(
        "signedIn" to auth.isSignedIn(),
        "accountKey" to auth.thumbnailAccountKey(),
        "maskedEmail" to auth.getMaskedEmail(),
        "displayName" to auth.getDisplayName(),
        "hasDriveScope" to auth.hasDriveScopeCached(),
        "needsReauth" to auth.needsReauth(),
    )

    fun onActivityResult(context: Context, requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != AUTH_REQUEST_CODE) return false
        val pending = pendingAuthResult
        val isConnect = pendingConnectStep
        pendingAuthResult = null
        pendingConnectStep = false
        val auth = DriveAuthManager.getInstance(context)
        if (resultCode == Activity.RESULT_OK && data != null) {
            val granted = try {
                auth.handleAuthorizationIntent(data)
            } catch (t: Throwable) {
                pending?.error("AUTH_FAILED", "授权失败，请重试", null)
                return true
            }
            if (isConnect) {
                pending?.success(
                    mapOf(
                        "signedIn" to auth.isSignedIn(),
                        "accountKey" to auth.thumbnailAccountKey(),
                        "authorized" to granted,
                        "needsReauth" to auth.needsReauth(),
                        "maskedEmail" to auth.getMaskedEmail(),
                        "displayName" to auth.getDisplayName(),
                    ),
                )
            } else {
                pending?.success(mapOf("authorized" to granted))
            }
        } else {
            if (isConnect) {
                pending?.success(
                    mapOf(
                        "signedIn" to auth.isSignedIn(),
                        "authorized" to false,
                        "needsReauth" to auth.needsReauth(),
                        "maskedEmail" to auth.getMaskedEmail(),
                        "displayName" to auth.getDisplayName(),
                    ),
                )
            } else {
                pending?.success(mapOf("authorized" to false))
            }
        }
        return true
    }

    private fun handleMethodCall(
        activity: Activity,
        appContext: Context,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val auth = DriveAuthManager.getInstance(appContext)
        when (call.method) {
            "getAuthState" -> {
                result.success(authState(auth))
            }
            "connectDrive" -> {
                scope.launch {
                    try {
                        if (!auth.isSignedIn()) {
                            auth.signIn(activity)
                        }
                        when (val outcome = auth.authorizeDriveScope(activity)) {
                            is DriveAuthOutcome.Authorized -> {
                                mainHandler.post {
                                    result.success(
                                        mapOf(
                                            "signedIn" to auth.isSignedIn(),
                                            "authorized" to true,
                                            "needsReauth" to false,
                                            "maskedEmail" to auth.getMaskedEmail(),
                                            "displayName" to auth.getDisplayName(),
                                        ),
                                    )
                                }
                            }
                            is DriveAuthOutcome.NeedsResolution -> {
                                val intentSender = outcome.result.pendingIntent?.intentSender
                                if (intentSender == null) {
                                    mainHandler.post {
                                        result.error("AUTH_FAILED", "无法打开授权页面", null)
                                    }
                                    return@launch
                                }
                                mainHandler.post {
                                    pendingAuthResult = result
                                    pendingConnectStep = true
                                    try {
                                        activity.startIntentSenderForResult(
                                            intentSender,
                                            AUTH_REQUEST_CODE,
                                            null,
                                            0,
                                            0,
                                            0,
                                            null,
                                        )
                                    } catch (e: IntentSender.SendIntentException) {
                                        pendingAuthResult = null
                                        pendingConnectStep = false
                                        result.error("AUTH_FAILED", "无法打开授权页面", null)
                                    }
                                }
                            }
                        }
                    } catch (t: Throwable) {
                        DriveLog.w("[DRIVE] connectDrive error=${t.javaClass.simpleName}")
                        mainHandler.post {
                            result.error("CONNECT_FAILED", "连接失败，请重试", null)
                        }
                    }
                }
            }
            "signIn" -> {
                scope.launch {
                    try {
                        val res = auth.signIn(activity)
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "signedIn" to true,
                                    "maskedEmail" to res.maskedEmail,
                                    "displayName" to res.displayName,
                                ),
                            )
                        }
                    } catch (t: Throwable) {
                        DriveLog.w("[DRIVE] signIn error=${t.javaClass.simpleName}")
                        mainHandler.post {
                            result.error("SIGN_IN_FAILED", "登录失败，请重试", null)
                        }
                    }
                }
            }
            "authorizeDrive" -> {
                scope.launch {
                    try {
                        when (val outcome = auth.authorizeDriveScope(activity, forceClearToken = true)) {
                            is DriveAuthOutcome.Authorized -> {
                                mainHandler.post { result.success(mapOf("authorized" to true)) }
                            }
                            is DriveAuthOutcome.NeedsResolution -> {
                                val intentSender = outcome.result.pendingIntent?.intentSender
                                if (intentSender == null) {
                                    mainHandler.post {
                                        result.error("AUTH_FAILED", "授权失败，请重试", null)
                                    }
                                    return@launch
                                }
                                mainHandler.post {
                                    pendingAuthResult = result
                                    pendingConnectStep = false
                                    try {
                                        activity.startIntentSenderForResult(
                                            intentSender,
                                            AUTH_REQUEST_CODE,
                                            null,
                                            0,
                                            0,
                                            0,
                                            null,
                                        )
                                    } catch (e: IntentSender.SendIntentException) {
                                        pendingAuthResult = null
                                        result.error("AUTH_FAILED", "无法打开授权页面", null)
                                    }
                                }
                            }
                        }
                    } catch (t: Throwable) {
                        DriveLog.w("[DRIVE] authorizeDrive error=${t.javaClass.simpleName}")
                        mainHandler.post {
                            result.error("AUTH_FAILED", "授权失败，请重试", null)
                        }
                    }
                }
            }
            "signOut", "disconnectOnly" -> {
                scope.launch {
                    auth.signOutOnly()
                    DriveUploadStore(appContext).clearAllFolders()
                    mainHandler.post { result.success(true) }
                }
            }
            "disconnectAndRevoke" -> {
                scope.launch {
                    auth.disconnectAndRevoke(activity)
                    DriveUploadStore(appContext).clearAllFolders()
                    mainHandler.post { result.success(true) }
                }
            }
            "getStorageQuota" -> {
                scope.launch {
                    try {
                        val quota = DriveApiClient().getStorageQuota(auth.tokenProvider(appContext))
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "limitBytes" to quota.limitBytes,
                                    "usageBytes" to quota.usageBytes,
                                    "usageInDriveBytes" to quota.usageInDriveBytes,
                                    "usageInDriveTrashBytes" to quota.usageInDriveTrashBytes,
                                ),
                            )
                        }
                    } catch (e: DriveApiException) {
                        val code = if (e.code == "needs_auth") "NEEDS_REAUTH" else "QUOTA_FAILED"
                        mainHandler.post {
                            result.error(code, e.message, null)
                        }
                    } catch (t: Throwable) {
                        DriveLog.w("[DRIVE] getStorageQuota error=${t.javaClass.simpleName}")
                        mainHandler.post {
                            result.error("QUOTA_FAILED", "无法获取云端空间信息", null)
                        }
                    }
                }
            }
            "testBackgroundToken" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val delayMs = (args["delayMs"] as? Number)?.toLong() ?: 0L
                val intent = Intent(appContext, TransferService::class.java).apply {
                    action = ACTION_DRIVE_BG_TOKEN_TEST
                    putExtra(EXTRA_DELAY_MS, delayMs)
                }
                ContextCompat.startForegroundService(appContext, intent)
                result.success(true)
            }
            "ensureEasySaveFolder" -> {
                scope.launch {
                    try {
                        val store = DriveUploadStore(appContext)
                        val api = DriveApiClient()
                        val tp = auth.tokenProvider(appContext)
                        val folderId = api.ensureFolder("EasySave", tp, null, store, verifyCached = true)
                        api.ensurePostsFolder(tp, store, verifyCached = true)
                        mainHandler.post { result.success(mapOf("folderId" to folderId)) }
                    } catch (e: DriveApiException) {
                        val code = if (e.code == "needs_auth") "NEEDS_REAUTH" else "FOLDER_FAILED"
                        mainHandler.post { result.error(code, e.message, null) }
                    } catch (t: Throwable) {
                        DriveLog.w("[DRIVE] ensureFolder error=${t.javaClass.simpleName}")
                        mainHandler.post {
                            result.error("FOLDER_FAILED", "创建或查询文件夹失败，请重试", null)
                        }
                    }
                }
            }
            "uploadFile" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val filePath = args["filePath"] as? String
                val fileName = args["fileName"] as? String
                val mimeType = (args["mimeType"] as? String) ?: "application/octet-stream"
                val assetId = args["assetId"] as? String
                val slowMode = args["slowMode"] == true
                val uploadId = (args["uploadId"] as? String)?.takeIf { it.isNotBlank() }
                    ?: UUID.randomUUID().toString()
                if (filePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "请选择有效的本地文件", null)
                    return
                }
                val intent = Intent(appContext, TransferService::class.java).apply {
                    action = ACTION_DRIVE_UPLOAD
                    putExtra(EXTRA_UPLOAD_ID, uploadId)
                    putExtra(EXTRA_FILE_PATH, filePath)
                    putExtra(EXTRA_FILE_NAME, fileName)
                    putExtra(EXTRA_MIME_TYPE, mimeType)
                    putExtra(EXTRA_SLOW_MODE, slowMode)
                    if (!assetId.isNullOrBlank()) putExtra(EXTRA_ASSET_ID, assetId)
                }
                ContextCompat.startForegroundService(appContext, intent)
                result.success(mapOf("uploadId" to uploadId))
            }
            "resumeLatestUpload" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val slowMode = args["slowMode"] == true
                scope.launch {
                    val session = DriveUploadStore(appContext).getLatest()
                    if (session == null || session.state == DriveUploadState.COMPLETED) {
                        mainHandler.post {
                            result.error("NO_SESSION", "没有可继续的未完成上传", null)
                        }
                        return@launch
                    }
                    val intent = Intent(appContext, TransferService::class.java).apply {
                        action = ACTION_DRIVE_UPLOAD
                        putExtra(EXTRA_UPLOAD_ID, session.uploadId)
                        putExtra(EXTRA_FILE_PATH, session.localPath)
                        putExtra(EXTRA_FILE_NAME, session.fileName)
                        putExtra(EXTRA_MIME_TYPE, session.mimeType)
                        putExtra(EXTRA_SLOW_MODE, slowMode)
                        if (!session.assetId.isNullOrBlank()) putExtra(EXTRA_ASSET_ID, session.assetId)
                    }
                    ContextCompat.startForegroundService(appContext, intent)
                    mainHandler.post { result.success(mapOf("uploadId" to session.uploadId)) }
                }
            }
            "getLatestUploadSession" -> {
                scope.launch {
                    val session = DriveUploadStore(appContext).getLatest()
                    mainHandler.post {
                        if (session == null) {
                            result.success(null)
                        } else {
                            result.success(
                                mapOf(
                                    "uploadId" to session.uploadId,
                                    "fileName" to session.fileName,
                                    "fileSize" to session.fileSize,
                                    "uploadedBytes" to session.uploadedBytes,
                                    "state" to session.state.value,
                                    "driveFileId" to session.driveFileId,
                                    "hasSessionUri" to !session.sessionUri.isNullOrBlank(),
                                ),
                            )
                        }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    /**
     * Executed inside TransferService (dataSync foreground service, no Activity).
     */
    fun handleServiceIntent(service: TransferService, intent: Intent?, serviceScope: CoroutineScope): Boolean {
        val action = intent?.action ?: return false
        return when (action) {
            ACTION_DRIVE_BG_TOKEN_TEST -> {
                val delayMs = intent.getLongExtra(EXTRA_DELAY_MS, 0L)
                serviceScope.launch(Dispatchers.IO) {
                    if (delayMs > 0L) {
                        delay(delayMs)
                    }
                    val startMs = System.currentTimeMillis()
                    val auth = DriveAuthManager.getInstance(service)
                    val api = DriveApiClient()
                    val store = DriveUploadStore(service)
                    try {
                        when (val outcome = auth.authorizeDriveScope(service)) {
                            is DriveAuthOutcome.Authorized -> {
                                val tp = auth.tokenProvider(service)
                                var listStatus = "error"
                                var fileCount = -1
                                try {
                                    val folderId = api.ensureFolder("EasySave", tp, null, store, verifyCached = true)
                                    val (code, count) = api.listFolderFilesCount(folderId, tp)
                                    listStatus = code.toString()
                                    fileCount = count
                                } catch (e: DriveApiException) {
                                    listStatus = (e.statusCode ?: e.code).toString()
                                } catch (t: Throwable) {
                                    listStatus = t.javaClass.simpleName
                                }
                                val elapsed = System.currentTimeMillis() - startMs
                                DriveLog.bgAuthorize(hasResolution = false, silentOk = true, listStatus = listStatus)
                                emitEvent(
                                    mapOf(
                                        "type" to "bg_token_test",
                                        "ok" to (listStatus == "200"),
                                        "hasResolution" to false,
                                        "silentOk" to true,
                                        "listStatus" to listStatus,
                                        "fileCount" to fileCount,
                                        "durationMs" to elapsed,
                                    ),
                                )
                            }
                            is DriveAuthOutcome.NeedsResolution -> {
                                val elapsed = System.currentTimeMillis() - startMs
                                DriveLog.bgAuthorize(hasResolution = true, silentOk = false, listStatus = "skipped")
                                emitEvent(
                                    mapOf(
                                        "type" to "bg_token_test",
                                        "ok" to false,
                                        "hasResolution" to true,
                                        "silentOk" to false,
                                        "listStatus" to "skipped",
                                        "durationMs" to elapsed,
                                    ),
                                )
                            }
                        }
                    } catch (t: Throwable) {
                        val elapsed = System.currentTimeMillis() - startMs
                        DriveLog.bgAuthorize(hasResolution = false, silentOk = false, listStatus = t.javaClass.simpleName)
                        emitEvent(
                            mapOf(
                                "type" to "bg_token_test",
                                "ok" to false,
                                "hasResolution" to false,
                                "silentOk" to false,
                                "listStatus" to t.javaClass.simpleName,
                                "durationMs" to elapsed,
                            ),
                        )
                    }
                }
                true
            }
            ACTION_DRIVE_UPLOAD -> {
                val uploadId = intent.getStringExtra(EXTRA_UPLOAD_ID) ?: UUID.randomUUID().toString()
                val filePath = intent.getStringExtra(EXTRA_FILE_PATH) ?: return true
                val fileName = intent.getStringExtra(EXTRA_FILE_NAME) ?: File(filePath).name
                val mimeType = intent.getStringExtra(EXTRA_MIME_TYPE) ?: "application/octet-stream"
                val assetId = intent.getStringExtra(EXTRA_ASSET_ID)
                val slowMode = intent.getBooleanExtra(EXTRA_SLOW_MODE, false)

                serviceScope.launch(Dispatchers.IO) {
                    val auth = DriveAuthManager.getInstance(service)
                    val api = DriveApiClient()
                    val store = DriveUploadStore(service)
                    val tokenProvider = auth.tokenProvider(service)
                    val checker = TransferService.sharedNetworkChecker ?: AndroidNetworkCapabilityChecker(service)
                    val platform = assetId?.substringBefore(':', "")?.trim().orEmpty()
                    if (platform !in DriveUploadScheduler.ALLOWED_PLATFORMS) {
                        DriveLog.enqueueRejected("no_platform")
                        emitEvent(
                            mapOf(
                                "type" to "upload_error",
                                "uploadId" to uploadId,
                                "code" to "no_platform",
                                "message" to "缺少有效平台信息，已拒绝入队",
                            ),
                        )
                        return@launch
                    }
                    val postId = assetId?.substringAfter(':', "")?.substringBefore('#', "") ?: ""
                    val itemIdx = assetId?.substringAfter('#', "")?.substringBefore(':', "")?.toIntOrNull() ?: 1
                    val props = if (postId.isNotBlank()) {
                        DriveApiClient.buildMediaAppProperties(platform, postId, itemIdx)
                    } else {
                        emptyMap()
                    }
                    try {
                        val folderId = api.ensureMediaFolderPath(platform, tokenProvider, store, verifyCached = true)
                        api.ensurePostsFolder(tokenProvider, store, verifyCached = true)
                        val res = api.uploadFileResumable(
                            uploadId = uploadId,
                            file = File(filePath),
                            fileName = fileName,
                            mimeType = mimeType,
                            folderId = folderId,
                            assetId = assetId,
                            tokenProvider = tokenProvider,
                            store = store,
                            appProperties = props,
                            folderRecovery = {
                                store.clearAllFolders()
                                api.ensureMediaFolderPath(platform, tokenProvider, store, verifyCached = true)
                            },
                            chunkSizeBytesOverride = if (slowMode) DriveApiClient.SLOW_CHUNK_SIZE_BYTES else null,
                            chunkDelayMs = if (slowMode) 2000L else 0L,
                            networkChecker = checker,
                            waitForNetwork = { waitForNetwork(checker) },
                            onProgress = { uploaded, total, chunkIdx, totalChunks ->
                                emitEvent(
                                    mapOf(
                                        "type" to "upload_progress",
                                        "uploadId" to uploadId,
                                        "uploadedBytes" to uploaded,
                                        "totalBytes" to total,
                                        "chunkIndex" to chunkIdx,
                                        "totalChunks" to totalChunks,
                                    ),
                                )
                            },
                            onStateChanged = { state, uploaded, total ->
                                emitEvent(
                                    mapOf(
                                        "type" to "upload_state",
                                        "uploadId" to uploadId,
                                        "state" to state.value,
                                        "uploadedBytes" to uploaded,
                                        "totalBytes" to total,
                                    ),
                                )
                            },
                        )
                        emitEvent(
                            mapOf(
                                "type" to "upload_done",
                                "uploadId" to uploadId,
                                "driveFileId" to res.driveFileId,
                                "md5Checksum" to res.md5Checksum,
                                "uploadedBytes" to res.uploadedBytes,
                            ),
                        )
                    } catch (e: DriveApiException) {
                        val friendlyMsg = when (e.code) {
                            "needs_auth" -> "授权已失效，请重新授权后重试"
                            "md5_mismatch" -> "文件校验不一致，请重试"
                            "file_not_found" -> "本地文件不存在"
                            else -> "上传失败，请重试"
                        }
                        emitEvent(
                            mapOf(
                                "type" to "upload_error",
                                "uploadId" to uploadId,
                                "code" to e.code,
                                "message" to friendlyMsg,
                            ),
                        )
                    } catch (t: Throwable) {
                        DriveLog.retry("upload", t.javaClass.simpleName, "failed", 0L, 0L)
                        emitEvent(
                            mapOf(
                                "type" to "upload_error",
                                "uploadId" to uploadId,
                                "code" to "upload_failed",
                                "message" to "上传失败，请重试",
                            ),
                        )
                    }
                }
                true
            }
            else -> false
        }
    }

    private fun emitEvent(payload: Map<String, Any?>) {
        mainHandler.post {
            // build 113: drop dead sinks so the registry only holds live
            // engine connections (same fix as DriveUploadChannels).
            for (sink in eventSinks) {
                try {
                    sink.success(payload)
                } catch (t: Throwable) {
                    eventSinks.remove(sink)
                    DriveLog.w("[DRIVE] event_bridge state=sink_dropped channel=prototype error=${t.javaClass.simpleName} remaining=${eventSinks.size}")
                }
            }
        }
    }
}
