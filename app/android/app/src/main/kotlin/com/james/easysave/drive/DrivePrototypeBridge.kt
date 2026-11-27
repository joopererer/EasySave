package com.james.easysave.drive

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import com.james.easysave.transfer.TransferService
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/**
 * MethodChannel + EventChannel bridge and TransferService runner for the P1-0 Drive prototype.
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

    private val mainHandler = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val eventSinks = CopyOnWriteArrayList<EventChannel.EventSink>()

    private var pendingAuthResult: MethodChannel.Result? = null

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

    fun onActivityResult(context: Context, requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != AUTH_REQUEST_CODE) return false
        val pending = pendingAuthResult
        pendingAuthResult = null
        if (resultCode == Activity.RESULT_OK && data != null) {
            val granted = try {
                DriveAuthManager(context).handleAuthorizationIntent(data)
            } catch (t: Throwable) {
                pending?.error("AUTH_FAILED", t.message, null)
                return true
            }
            pending?.success(mapOf("authorized" to granted))
        } else {
            pending?.success(mapOf("authorized" to false))
        }
        return true
    }

    private fun handleMethodCall(
        activity: Activity,
        appContext: Context,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val auth = DriveAuthManager(appContext)
        when (call.method) {
            "getAuthState" -> {
                result.success(
                    mapOf(
                        "signedIn" to auth.isSignedIn(),
                        "maskedEmail" to auth.getMaskedEmail(),
                        "displayName" to auth.getDisplayName(),
                        "hasDriveScope" to auth.hasDriveScopeCached(),
                    ),
                )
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
                        mainHandler.post {
                            result.error("SIGN_IN_FAILED", t.message ?: t.javaClass.simpleName, null)
                        }
                    }
                }
            }
            "authorizeDrive" -> {
                scope.launch {
                    try {
                        when (val outcome = auth.authorizeDriveScope(activity)) {
                            is DriveAuthOutcome.Authorized -> {
                                mainHandler.post { result.success(mapOf("authorized" to true)) }
                            }
                            is DriveAuthOutcome.NeedsResolution -> {
                                val intentSender = outcome.result.pendingIntent?.intentSender
                                if (intentSender == null) {
                                    mainHandler.post {
                                        result.error("AUTH_FAILED", "Missing PendingIntent", null)
                                    }
                                    return@launch
                                }
                                mainHandler.post {
                                    pendingAuthResult = result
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
                                        result.error("AUTH_FAILED", e.message, null)
                                    }
                                }
                            }
                        }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("AUTH_FAILED", t.message ?: t.javaClass.simpleName, null)
                        }
                    }
                }
            }
            "signOut" -> {
                scope.launch {
                    auth.signOut()
                    mainHandler.post { result.success(true) }
                }
            }
            "testBackgroundToken" -> {
                val intent = Intent(appContext, TransferService::class.java).apply {
                    action = ACTION_DRIVE_BG_TOKEN_TEST
                }
                ContextCompat.startForegroundService(appContext, intent)
                result.success(true)
            }
            "ensureEasySaveFolder" -> {
                scope.launch {
                    try {
                        val folderId = DriveApiClient().ensureFolder(
                            folderName = "EasySave",
                            tokenProvider = auth.tokenProvider(appContext),
                        )
                        mainHandler.post { result.success(mapOf("folderId" to folderId)) }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("FOLDER_FAILED", t.message ?: t.javaClass.simpleName, null)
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
                val uploadId = (args["uploadId"] as? String)?.takeIf { it.isNotBlank() }
                    ?: UUID.randomUUID().toString()
                if (filePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "filePath and fileName are required", null)
                    return
                }
                val intent = Intent(appContext, TransferService::class.java).apply {
                    action = ACTION_DRIVE_UPLOAD
                    putExtra(EXTRA_UPLOAD_ID, uploadId)
                    putExtra(EXTRA_FILE_PATH, filePath)
                    putExtra(EXTRA_FILE_NAME, fileName)
                    putExtra(EXTRA_MIME_TYPE, mimeType)
                    if (!assetId.isNullOrBlank()) putExtra(EXTRA_ASSET_ID, assetId)
                }
                ContextCompat.startForegroundService(appContext, intent)
                result.success(mapOf("uploadId" to uploadId))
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
                                    "errorMessage" to session.errorMessage,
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
                serviceScope.launch(Dispatchers.IO) {
                    val startMs = System.currentTimeMillis()
                    val auth = DriveAuthManager(service)
                    try {
                        when (auth.authorizeDriveScope(service)) {
                            is DriveAuthOutcome.Authorized -> {
                                val elapsed = System.currentTimeMillis() - startMs
                                emitEvent(
                                    mapOf(
                                        "type" to "bg_token_test",
                                        "ok" to true,
                                        "hasResolution" to false,
                                        "durationMs" to elapsed,
                                    ),
                                )
                            }
                            is DriveAuthOutcome.NeedsResolution -> {
                                val elapsed = System.currentTimeMillis() - startMs
                                emitEvent(
                                    mapOf(
                                        "type" to "bg_token_test",
                                        "ok" to false,
                                        "hasResolution" to true,
                                        "durationMs" to elapsed,
                                    ),
                                )
                            }
                        }
                    } catch (t: Throwable) {
                        val elapsed = System.currentTimeMillis() - startMs
                        emitEvent(
                            mapOf(
                                "type" to "bg_token_test",
                                "ok" to false,
                                "error" to (t.message ?: t.javaClass.simpleName),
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

                serviceScope.launch(Dispatchers.IO) {
                    val auth = DriveAuthManager(service)
                    val api = DriveApiClient()
                    val store = DriveUploadStore(service)
                    val tokenProvider = auth.tokenProvider(service)
                    try {
                        val folderId = api.ensureFolder("EasySave", tokenProvider)
                        val res = api.uploadFileResumable(
                            uploadId = uploadId,
                            file = File(filePath),
                            fileName = fileName,
                            mimeType = mimeType,
                            folderId = folderId,
                            assetId = assetId,
                            tokenProvider = tokenProvider,
                            store = store,
                            onProgress = { uploaded, total ->
                                emitEvent(
                                    mapOf(
                                        "type" to "upload_progress",
                                        "uploadId" to uploadId,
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
                    } catch (t: Throwable) {
                        emitEvent(
                            mapOf(
                                "type" to "upload_error",
                                "uploadId" to uploadId,
                                "error" to (t.message ?: t.javaClass.simpleName),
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
            eventSinks.forEach { sink ->
                try {
                    sink.success(payload)
                } catch (_: Throwable) {
                }
            }
        }
    }
}

