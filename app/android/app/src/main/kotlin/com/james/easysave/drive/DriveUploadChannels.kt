package com.james.easysave.drive

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.james.easysave.MediaStoreBridge
import com.james.easysave.transfer.AndroidNetworkCapabilityChecker
import com.james.easysave.transfer.TransferService
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Formal Flutter <-> Kotlin bridge for Google Drive upload queue (P1-2).
 *
 * MethodChannel: "easysave/drive"
 * EventChannel: "easysave/drive/events"
 */
object DriveUploadChannels {
    const val METHOD_CHANNEL_NAME = "easysave/drive"
    const val EVENT_CHANNEL_NAME = "easysave/drive/events"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val eventSinks = CopyOnWriteArrayList<EventChannel.EventSink>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @Volatile
    private var sharedScheduler: DriveUploadScheduler? = null

    @Synchronized
    fun getOrCreateScheduler(context: Context): DriveUploadScheduler {
        sharedScheduler?.let { return it }
        val appContext = context.applicationContext
        val store = DriveUploadStore(appContext)
        val auth = DriveAuthManager.getInstance(appContext)
        val checker = TransferService.sharedNetworkChecker ?: AndroidNetworkCapabilityChecker(appContext).also {
            TransferService.sharedNetworkChecker = it
        }
        val scheduler = DriveUploadScheduler(
            jobStore = store,
            folderCache = store,
            apiClient = DriveApiClient(),
            tokenProvider = auth.tokenProvider(appContext),
            mediaResolver = { mediaId ->
                val info = MediaStoreBridge.resolvePresentMedia(appContext, mediaId) ?: return@DriveUploadScheduler null
                ResolvedDriveSource(
                    source = ContentUriUploadSource(appContext.contentResolver, info.uri, info.size),
                    size = info.size,
                    mimeType = info.mimeType,
                    fileName = info.displayName,
                )
            },
            networkChecker = checker,
            scope = scope,
            eventListener = { event -> broadcastEvent(event) },
        )
        scheduler.restoreFromStore()
        sharedScheduler = scheduler
        return scheduler
    }

    fun onNetworkChanged(isAvailable: Boolean) {
        sharedScheduler?.send(DriveSchedulerEvent.NetworkChanged(isAvailable))
    }

    fun register(context: Context, messenger: BinaryMessenger) {
        val appContext = context.applicationContext
        MethodChannel(messenger, METHOD_CHANNEL_NAME).setMethodCallHandler { call, result ->
            handleMethodCall(appContext, call, result)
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

    private fun handleMethodCall(context: Context, call: MethodCall, result: MethodChannel.Result) {
        val scheduler = getOrCreateScheduler(context)
        when (call.method) {
            "enqueueUpload" -> {
                val filesRaw = (call.arguments as? Map<*, *>)?.get("files") as? List<*> ?: emptyList<Any?>()
                val jobs = filesRaw.mapNotNull { item ->
                    val map = item as? Map<*, *> ?: return@mapNotNull null
                    val mediaId = (map["mediaId"] as? String)?.trim().orEmpty()
                    val platform = (map["platform"] as? String)?.trim().orEmpty()
                    val postId = (map["postId"] as? String)?.trim().orEmpty()
                    val itemIndex = (map["itemIndex"] as? Number)?.toInt() ?: 1
                    val role = (map["role"] as? String)?.trim()?.takeIf { it.isNotBlank() } ?: "main"
                    val assetId = (map["assetId"] as? String)?.trim()?.takeIf { it.isNotBlank() }
                        ?: DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, role)
                    val fileName = (map["fileName"] as? String)?.trim().orEmpty()
                    val mimeType = (map["mimeType"] as? String)?.trim()?.takeIf { it.isNotBlank() }
                        ?: "application/octet-stream"
                    val downloadedAt = (map["downloadedAt"] as? Number)?.toLong() ?: System.currentTimeMillis()
                    val expectedSize = (map["expectedSize"] as? Number)?.toLong() ?: 0L

                    if (platform !in DriveUploadScheduler.ALLOWED_PLATFORMS) {
                        DriveLog.enqueueRejected("no_platform")
                        return@mapNotNull null
                    }
                    if (mediaId.isBlank() || postId.isBlank()) {
                        return@mapNotNull null
                    }

                    DriveUploadJob(
                        assetId = assetId,
                        mediaId = mediaId,
                        platform = platform,
                        postId = postId,
                        itemIndex = itemIndex,
                        role = role,
                        fileName = fileName,
                        mimeType = mimeType,
                        downloadedAt = downloadedAt,
                        expectedSize = expectedSize,
                    )
                }
                if (jobs.isNotEmpty()) {
                    TransferService.startService(context)
                    scheduler.send(DriveSchedulerEvent.Enqueue(jobs))
                }
                result.success(mapOf("enqueued" to jobs.size))
            }
            "cancel" -> {
                val assetId = call.argument<String>("assetId")
                if (!assetId.isNullOrBlank()) {
                    scheduler.cancel(assetId)
                }
                result.success(null)
            }
            "retry" -> {
                val assetId = call.argument<String>("assetId")
                if (!assetId.isNullOrBlank()) {
                    TransferService.startService(context)
                    scheduler.retry(assetId)
                }
                result.success(null)
            }
            "snapshot" -> {
                val list = scheduler.snapshot().map { job ->
                    mapOf(
                        "assetId" to job.assetId,
                        "mediaId" to job.mediaId,
                        "platform" to job.platform,
                        "postId" to job.postId,
                        "itemIndex" to job.itemIndex,
                        "role" to job.role,
                        "fileName" to job.fileName,
                        "mimeType" to job.mimeType,
                        "downloadedAt" to job.downloadedAt,
                        "expectedSize" to job.expectedSize,
                        "uploadedBytes" to job.uploadedBytes,
                        "state" to job.state.value,
                        "reason" to job.reason,
                        "driveFileId" to job.driveFileId,
                    )
                }
                result.success(list)
            }
            else -> result.notImplemented()
        }
    }

    private fun broadcastEvent(event: DriveUploadProgressEvent) {
        val payload = mapOf(
            "type" to event.type,
            "assetId" to event.assetId,
            "state" to event.state.value,
            "uploadedBytes" to event.uploadedBytes,
            "totalBytes" to event.totalBytes,
            "reason" to event.reason,
            "driveFileId" to event.driveFileId,
        )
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

