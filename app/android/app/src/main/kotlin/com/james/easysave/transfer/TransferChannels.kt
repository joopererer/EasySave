package com.james.easysave.transfer

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.james.easysave.drive.DriveApiClient
import com.james.easysave.drive.DriveAuthManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 传输服务与 Flutter 交互通道。
 *
 * MethodChannel: "easysave/transfer"
 * EventChannel: "easysave/transfer/events"
 */
object TransferChannels {
    const val METHOD_CHANNEL_NAME = "easysave/transfer"
    const val EVENT_CHANNEL_NAME = "easysave/transfer/events"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val eventSinks = CopyOnWriteArrayList<EventChannel.EventSink>()
    private val channelScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    /**
     * One entry of the `files` list of `ackHistoryWritten`: the facts the Dart
     * history writer knew when it wrote the row. The native auto-backup
     * prefers these; transfer.db and <jobId>.meta are only fallbacks.
     */
    data class AckHistoryFile(
        val jobId: String,
        val mediaId: String,
        val platform: String,
        val postId: String,
        val itemIndex: Int,
        val role: String,
        val fileName: String? = null,
        val mimeType: String? = null,
        val expectedSize: Long? = null,
        val downloadedAt: Long? = null,
        val assetId: String? = null,
        val driveFileId: String? = null,
    )

    private fun historySnapshot(context: Context, job: TransferJob, store: TransferStore, details: Boolean = false): Map<String, Any?> {
        val base = job.toMap()
        if (job.jobId.startsWith("xfer_") && job.state !in setOf(JobState.DONE, JobState.CANCELED)) {
            return downloadSnapshot(context, job, base, details)
        }
        if (!job.jobId.startsWith("drive-restore-")) return base
        if (job.state == JobState.FAILED) store.missingAsset(job.jobId)?.let {
            return base + mapOf("driveAssetId" to it, "restoreFailure" to "cloud_missing", "cloudMissing" to true)
        }
        val file = java.io.File(context.filesDir, "transfers/${job.jobId}.meta")
        val meta = TransferMeta.read(file) ?: return base
        val payload = meta.driveRestore ?: return base
        return base + mapOf(
            "driveAssetId" to payload.optString("assetId"),
            "driveFileId" to payload.optString("fileId"),
            "restoreStartedAtMicros" to payload.optLong("restoreStartedAtMicros").takeIf { it > 0 },
            "restoreFailure" to meta.restoreFailure,
            "cloudMissing" to (job.state == JobState.FAILED &&
                (meta.restoreFailure == "cloud_missing" ||
                    com.james.easysave.drive.DriveUploadStore(context).use { store ->
                        store.getJob(payload.optString("assetId"))?.let {
                            it.state == com.james.easysave.drive.DriveJobState.CLOUD_MISSING &&
                                it.driveFileId == payload.optString("fileId")
                        } == true
                    })),
            "platform" to job.platform,
            "postId" to job.postId,
            "itemIndex" to job.itemIndex,
            "title" to (job.title ?: payload.optString("originalName")),
        )
    }

    private fun downloadSnapshot(context: Context, job: TransferJob, base: Map<String, Any?>, details: Boolean): Map<String, Any?> {
        val identity = base + mapOf("platform" to job.platform, "postId" to job.postId)
        if (job.state.isInFlight && job.state != JobState.WAITING_NETWORK && job.state != JobState.WAITING_PAIR) return identity
        val dir = java.io.File(context.filesDir, "transfers")
        val part = java.io.File(dir, "${job.jobId}.part")
        val file = java.io.File(dir, "${job.jobId}.meta")
        val meta = if (details) TransferMeta.read(file) else null
        val source = meta?.provenance?.let { runCatching {
            com.james.easysave.provenance.ProvenanceRecord.fromMap(it)
        }.getOrNull() }
        val bytes = part.length()
        return identity + mapOf(
            "itemIndex" to job.itemIndex.takeIf { details },
            "bytesRead" to bytes, "totalBytes" to maxOf(job.totalBytes, meta?.total ?: 0L),
            "breakpointBytes" to bytes + file.length() + java.io.File(dir, "${job.jobId}.final").length(),
            "postTitle" to source?.title,
            "postUrl" to source?.sourceUrl?.takeIf { source.sourceId == job.postId && source.platform == job.platform },
        )
    }

    fun register(context: Context, messenger: BinaryMessenger) {
        val appContext = context.applicationContext

        // 1. MethodChannel
        MethodChannel(messenger, METHOD_CHANNEL_NAME).setMethodCallHandler { call, result ->
            handleMethodCall(appContext, call, result)
        }

        // 2. EventChannel (multi-engine safe: each engine removes only its own sink on cancel)
        EventChannel(messenger, EVENT_CHANNEL_NAME).setStreamHandler(object : EventChannel.StreamHandler {
            private var registeredSink: EventChannel.EventSink? = null

            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                if (events != null) {
                    registeredSink = events
                    eventSinks.add(events)
                }
            }

            override fun onCancel(arguments: Any?) {
                registeredSink?.let { eventSinks.remove(it) }
                registeredSink = null
            }
        })
    }

    private fun handleMethodCall(context: Context, call: MethodCall, result: MethodChannel.Result) {
        val scheduler = TransferService.getOrCreateScheduler(context)

        when (call.method) {
            "enqueueDriveRestore" -> {
                val requests = (call.arguments as? List<*>)?.filterIsInstance<Map<*, *>>().orEmpty()
                channelScope.launch(Dispatchers.IO) {
                    try {
                        val auth = DriveAuthManager.getInstance(context)
                        val api = DriveApiClient()
                        val tokens = auth.tokenProvider(context)
                        val ids = DriveRestoreQueue(context, scheduler).enqueueVerified(requests, refresh = { asset, account ->
                            if (auth.thumbnailAccountKey() != account) throw DriveRestoreQueue.Rejected("needs_auth")
                            try {
                                api.findByAssetId(asset, tokens)
                            } catch (e: Exception) {
                                if (e is kotlinx.coroutines.CancellationException) throw e
                                val unauthorized = auth.needsReauth() ||
                                    (e as? com.james.easysave.drive.DriveApiException)?.statusCode == 401
                                throw DriveRestoreQueue.Rejected(if (unauthorized) "needs_auth" else "remote_unavailable")
                            }
                        }) { member ->
                            if (auth.thumbnailAccountKey() != member.accountKey) throw DriveRestoreQueue.Rejected("needs_auth")
                            val meta = api.getFileMetadata(member.fileId, tokens)
                            if (meta.httpCode == 401 || auth.needsReauth()) throw DriveRestoreQueue.Rejected("needs_auth")
                            when {
                                meta.trashed -> throw DriveRestoreQueue.Rejected("remote_trashed")
                                meta.status == "cloud_not_found" && member.role == "live_video" ->
                                    throw DriveRestoreQueue.Rejected("live_video_missing")
                                // A transient metadata failure must not discard a reusable media cache.
                                meta.status == "cloud_error" -> member.role != "xmp"
                                else -> meta.status == "ok" && meta.size == member.size &&
                                    meta.md5Checksum.equals(member.md5, ignoreCase = true)
                            }
                        }
                        mainHandler.post { result.success(ids) }
                    } catch (rejected: DriveRestoreQueue.Rejected) {
                        mainHandler.post { result.error(rejected.code, null, rejected.item) }
                    } catch (_: Exception) {
                        mainHandler.post { result.error("restore_enqueue_failed", null, null) }
                    }
                }
            }
            "enqueue" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = (args["jobId"] as? String)?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString()
                val direction = Direction.fromValue(args["direction"] as? String ?: "download")
                val category = JobCategory.fromValue(args["category"] as? String ?: "image")
                val batchId = args["batchId"] as? String
                val pairId = args["pairId"] as? String
                val fakePlan = args["fakePlan"] as? String
                val batchTotalCount = (args["batchTotalCount"] as? Number)?.toInt() ?: 0

                if (batchId == "self_check_batch") {
                    MainThreadLagMonitor.start(channelScope)
                }

                val mime = args["mime"] as? String
                val policyKey = args["policyKey"] as? String
                val provenanceRaw = args["provenance"] as? Map<*, *>
                val provenance = provenanceRaw?.let { raw ->
                    fun convert(m: Map<*, *>): Map<String, Any?> {
                        return m.entries.associate { (k, v) ->
                            k.toString() to when (v) {
                                is Map<*, *> -> convert(v)
                                is List<*> -> v.map { item -> if (item is Map<*, *>) convert(item) else item }
                                else -> v
                            }
                        }
                    }
                    convert(raw)
                }
                val provPlatform = (args["platform"] as? String)?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                    ?: (provenance?.get("platform") as? String)?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                    ?: ((provenance?.get("source") as? Map<*, *>)?.get("platform") as? String)?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                    ?: policyKey?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                val provPostId = (args["postId"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
                    ?: (provenance?.get("sourceId") as? String)?.trim()?.takeIf { it.isNotEmpty() }
                    ?: ((provenance?.get("source") as? Map<*, *>)?.get("id") as? String)?.trim()?.takeIf { it.isNotEmpty() }
                val provItemIndex = (args["itemIndex"] as? Number)?.toInt()?.takeIf { it > 0 }
                    ?: (provenance?.get("itemIndex") as? Number)?.toInt()?.takeIf { it > 0 }
                    ?: ((provenance?.get("source") as? Map<*, *>)?.get("itemIndex") as? Number)?.toInt()?.takeIf { it > 0 }
                    ?: 1

                val job = TransferJob(
                    jobId = jobId,
                    direction = direction,
                    category = category,
                    batchId = batchId,
                    pairId = pairId,
                    fakePlan = fakePlan,
                    batchTotalCount = batchTotalCount,
                    platform = provPlatform,
                    postId = provPostId,
                    itemIndex = provItemIndex,
                    mime = mime,
                )

                val url = args["url"] as? String
                val localSourcePath = (args["localSourcePath"] as? String)?.takeIf { it.isNotBlank() }
                val headersRaw = (args["headers"] as? Map<*, *>) ?: emptyMap<Any?, Any?>()
                val headers = headersRaw.entries.associate { it.key.toString() to it.value.toString() }
                val cookie = args["cookie"] as? String
                val allowedCookieDomains = (args["allowedCookieDomains"] as? List<*>)?.mapNotNull { it as? String } ?: emptyList()
                val policyHostsRaw = (args["policyHosts"] as? List<*>)?.mapNotNull { it as? Map<*, *> } ?: emptyList()
                val policyHosts = policyHostsRaw.mapNotNull {
                    val domain = it["domain"] as? String ?: return@mapNotNull null
                    val includeSubdomains = (it["includeSubdomains"] as? Boolean) ?: false
                    com.james.easysave.policy.MediaPolicyRedirects.HostRule(domain, includeSubdomains)
                }

                val meta = if (url.isNullOrBlank() && localSourcePath.isNullOrBlank()) {
                    null
                } else {
                    TransferParamsRegistry.set(
                        jobId,
                        TransferDownloadParams(
                            url = url ?: "",
                            headers = headers,
                            cookie = cookie,
                            allowedCookieDomains = allowedCookieDomains,
                            policyHosts = policyHosts,
                            mime = mime,
                            policyKey = policyKey,
                            provenance = provenance,
                            localSourcePath = localSourcePath,
                        )
                    )
                    TransferMeta(
                        url = url ?: "",
                        mime = mime,
                        policyKey = policyKey,
                        provenance = provenance,
                        requiresCookie = localSourcePath == null && !cookie.isNullOrBlank(),
                        localSourcePath = localSourcePath,
                    )
                }
                // build 138: the .meta file is only read after completion
                // (history ack / restore / re-resolve) and the notification /
                // service-start calls are Binder round trips, so none of them
                // belong on the main thread while a download is running.
                // Order is preserved: meta -> service -> Enqueue -> reply.
                channelScope.launch(Dispatchers.IO) {
                    try {
                        com.james.easysave.HostService.dismissParsingNotification(context)
                        if (meta != null) {
                            val transfersDir = java.io.File(context.filesDir, "transfers")
                            TransferMeta.write(java.io.File(transfersDir, "$jobId.meta"), meta)
                        }
                        // 启动前台服务保活
                        TransferService.startService(context)
                        scheduler.send(SchedulerEvent.Enqueue(job))
                        mainHandler.post { result.success(jobId) }
                    } catch (t: Throwable) {
                        mainHandler.post { result.error("enqueue_failed", t.message, null) }
                    }
                }
            }
            "pause" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String
                if (jobId != null) {
                    scheduler.send(SchedulerEvent.Pause(jobId))
                    result.success(true)
                } else {
                    result.error("INVALID_ARGUMENT", "Missing jobId", null)
                }
            }
            "resume" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String
                if (jobId != null) {
                    TransferService.startService(context)
                    scheduler.send(SchedulerEvent.Resume(jobId))
                    result.success(true)
                } else {
                    result.error("INVALID_ARGUMENT", "Missing jobId", null)
                }
            }
            "discardDownload" -> {
                val id = call.argument<String>("jobId").orEmpty()
                val created = call.argument<Number>("createdAt")?.toLong() ?: -1L
                val updated = call.argument<Number>("updatedAt")?.toLong() ?: -1L
                scheduler.send(SchedulerEvent.Discard(id, created, updated) { ok ->
                    mainHandler.post { result.success(ok) }
                })
            }
            "cancel" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String
                if (jobId != null) {
                    scheduler.send(SchedulerEvent.Cancel(jobId))
                    scheduler.send(SchedulerEvent.GetSnapshot { jobs ->
                        val state = jobs.firstOrNull { it.jobId == jobId }?.state
                        mainHandler.post { result.success(state == null || state == JobState.CANCELED) }
                    })
                } else {
                    result.error("INVALID_ARGUMENT", "Missing jobId", null)
                }
            }
            "retry" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String
                if (jobId != null) {
                    TransferService.startService(context)
                    scheduler.send(SchedulerEvent.Retry(jobId))
                    result.success(true)
                } else {
                    result.error("INVALID_ARGUMENT", "Missing jobId", null)
                }
            }
            "snapshot" -> {
                val details = call.argument<Boolean>("downloadDetails") == true
                scheduler.send(SchedulerEvent.GetSnapshot { list ->
                    channelScope.launch(Dispatchers.IO) {
                        val data = list.map {
                            historySnapshot(context, it, scheduler.store, details) + ("waitingWifi" to scheduler.isWaitingForRestoreWifi(it))
                        }
                        mainHandler.post { result.success(data) }
                    }
                })
            }
            "clearSelfCheckJobs" -> {
                scheduler.send(SchedulerEvent.ClearJobsByBatch("self_check_batch") {
                    MainThreadLagMonitor.stop()
                    mainHandler.post {
                        result.success(true)
                    }
                })
            }
            "updateUrlAndResume" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String
                val newUrl = args["url"] as? String
                if (jobId.isNullOrBlank() || newUrl.isNullOrBlank()) {
                    result.error("INVALID_ARGUMENT", "Missing jobId or url", null)
                    return
                }
                val headersRaw = (args["headers"] as? Map<*, *>) ?: emptyMap<Any?, Any?>()
                val headers = headersRaw.entries.associate { it.key.toString() to it.value.toString() }
                val cookie = args["cookie"] as? String
                val allowedCookieDomains = (args["allowedCookieDomains"] as? List<*>)?.mapNotNull { it as? String }
                val policyHostsRaw = (args["policyHosts"] as? List<*>)?.mapNotNull { it as? Map<*, *> }
                val policyHosts = policyHostsRaw?.mapNotNull {
                    val domain = it["domain"] as? String ?: return@mapNotNull null
                    val includeSubdomains = (it["includeSubdomains"] as? Boolean) ?: false
                    com.james.easysave.policy.MediaPolicyRedirects.HostRule(domain, includeSubdomains)
                }

                val existingParams = TransferParamsRegistry.get(jobId)
                val hasCookieArg = args.containsKey("cookie") || allowedCookieDomains != null
                val resolvedCookie = if (hasCookieArg) cookie else existingParams?.cookie
                TransferParamsRegistry.set(
                    jobId,
                    TransferDownloadParams(
                        url = newUrl,
                        headers = if (headers.isNotEmpty()) headers else (existingParams?.headers ?: emptyMap()),
                        cookie = resolvedCookie,
                        allowedCookieDomains = allowedCookieDomains ?: (existingParams?.allowedCookieDomains ?: emptyList()),
                        policyHosts = policyHosts ?: (existingParams?.policyHosts ?: emptyList()),
                        mime = (args["mime"] as? String) ?: existingParams?.mime,
                        policyKey = (args["policyKey"] as? String) ?: existingParams?.policyKey,
                        provenance = existingParams?.provenance,
                    )
                )
                // build 138: the .meta read-modify-write is disk IO; keep it
                // (and the service / resume Binder calls) off the main thread.
                channelScope.launch(Dispatchers.IO) {
                    try {
                        val transfersDir = java.io.File(context.filesDir, "transfers")
                        val metaFile = java.io.File(transfersDir, "$jobId.meta")
                        val oldMeta = TransferMeta.read(metaFile)
                        TransferMeta.write(
                            metaFile,
                            (oldMeta ?: TransferMeta(url = newUrl)).copy(
                                url = newUrl,
                                requiresCookie = !resolvedCookie.isNullOrBlank(),
                            )
                        )
                        TransferService.startService(context)
                        scheduler.send(SchedulerEvent.Resume(jobId))
                        mainHandler.post { result.success(true) }
                    } catch (t: Throwable) {
                        mainHandler.post { result.error("resume_failed", t.message, null) }
                    }
                }
            }
            "markFailed" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String
                val reason = (args["reason"] as? String)?.takeIf { it.isNotBlank() } ?: "reresolve_failed"
                if (jobId != null) {
                    scheduler.send(SchedulerEvent.MarkFailed(jobId, reason))
                    result.success(true)
                } else {
                    result.error("INVALID_ARGUMENT", "Missing jobId", null)
                }
            }
            "queryHistoryPending" -> {
                channelScope.launch(Dispatchers.IO) {
                    val pending = scheduler.store.getHistoryPendingJobs().map { historySnapshot(context, it, scheduler.store) }
                    mainHandler.post { result.success(pending) }
                }
            }
            "claimHistoryWrite" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val batchId = args["batchId"] as? String
                if (batchId.isNullOrBlank()) {
                    result.success(false)
                    return
                }
                channelScope.launch(Dispatchers.IO) {
                    val claimed = scheduler.store.claimHistoryWrite(batchId)
                    mainHandler.post { result.success(claimed) }
                }
            }
            "claimMigration" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val batchId = args["batchId"] as? String
                if (batchId.isNullOrBlank()) {
                    result.success(false)
                    return
                }
                // build 138: same shape as claimHistoryWrite; the claim touches
                // the store off the main thread so a running download never
                // waits behind it.
                channelScope.launch(Dispatchers.IO) {
                    val claimed = scheduler.store.claimMigration(batchId)
                    mainHandler.post { result.success(claimed) }
                }
            }
            "ackHistoryWritten" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobIds = (args["jobIds"] as? List<*>)?.mapNotNull { it as? String } ?: emptyList()
                // Per-file facts sent by the Dart history writer. Preferred
                // over transfer.db: everything is known at ack time there.
                val filesRaw = args["files"] as? List<*>
                val ackFiles = filesRaw?.mapNotNull { raw ->
                    val map = raw as? Map<*, *> ?: return@mapNotNull null
                    val ackJobId = (map["jobId"] as? String)?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                    AckHistoryFile(
                        jobId = ackJobId,
                        mediaId = (map["mediaId"] as? String)?.trim().orEmpty(),
                        platform = (map["platform"] as? String)?.trim()?.lowercase().orEmpty(),
                        postId = (map["postId"] as? String)?.trim().orEmpty(),
                        itemIndex = (map["itemIndex"] as? Number)?.toInt() ?: 1,
                        role = (map["role"] as? String)?.trim()?.takeIf { it.isNotBlank() } ?: "main",
                        fileName = (map["fileName"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        mimeType = (map["mimeType"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        expectedSize = (map["expectedSize"] as? Number)?.toLong(),
                        downloadedAt = (map["downloadedAt"] as? Number)?.toLong(),
                        assetId = map["assetId"] as? String,
                        driveFileId = map["driveFileId"] as? String,
                    )
                } ?: emptyList()
                // build 110: post-level metadata (sourceUrl / title / author / AI
                // label) travels with the same ack so the native posts JSON task
                // can be built with no Flutter engine alive.
                val postsRaw = args["posts"] as? List<*>
                val postMetas = postsRaw?.mapNotNull { raw ->
                    val map = raw as? Map<*, *> ?: return@mapNotNull null
                    val platform = (map["platform"] as? String)?.trim()?.lowercase().orEmpty()
                    val postId = (map["postId"] as? String)?.trim().orEmpty()
                    if (platform.isBlank() || postId.isBlank()) return@mapNotNull null
                    com.james.easysave.drive.DrivePostMeta(
                        postKey = "$platform:$postId",
                        platform = platform,
                        postId = postId,
                        sourceUrl = (map["sourceUrl"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        title = (map["title"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        author = (map["author"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        aiLabel = (map["aiLabel"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        aiLabelSource = (map["aiLabelSource"] as? String)?.trim()?.takeIf { it.isNotBlank() },
                        downloadedAt = (map["downloadedAt"] as? Number)?.toLong() ?: 0L,
                    )
                } ?: emptyList()
                channelScope.launch(Dispatchers.IO) {
                    val transfersDir = java.io.File(context.filesDir, "transfers")
                    val restoreMetadata = jobIds.mapNotNull { jobId ->
                        val file = java.io.File(transfersDir, "$jobId.meta")
                        val payload = TransferMeta.read(file)?.driveRestore ?: return@mapNotNull null
                        jobId to (file to runCatching { DriveRestoreSource.fromJson(payload) }.getOrNull())
                    }.toMap()
                    val restoredIds = ackFiles.mapNotNull { file ->
                        val source = restoreMetadata[file.jobId]?.second ?: return@mapNotNull null
                        file.jobId.takeIf {
                            com.james.easysave.drive.DriveUploadChannels.recordRestoreAck(context, source, file)
                        }
                    }.toSet()
                    val acknowledgedIds = jobIds.filter { it !in restoreMetadata || it in restoredIds }
                    val acknowledgedFiles = ackFiles.filter { it.jobId in acknowledgedIds }
                    com.james.easysave.drive.DriveUploadChannels.recordPostMeta(context, postMetas)
                    com.james.easysave.drive.DriveUploadChannels.maybeAutoEnqueueFromAck(
                        context,
                        jobIds.filterNot(restoreMetadata::containsKey),
                        scheduler.store,
                        ackFiles = acknowledgedFiles,
                    )
                    com.james.easysave.drive.DriveUploadChannels.clearLocalDeletedOnAck(
                        context,
                        postMetas = postMetas,
                        ackFiles = acknowledgedFiles,
                    )
                    scheduler.store.clearHistoryPending(acknowledgedIds)
                    for ((jobId, metadata) in restoreMetadata) {
                        if (jobId !in restoredIds) continue
                        java.io.File(transfersDir, "$jobId.part").delete()
                        metadata.first.delete()
                    }
                    mainHandler.post { result.success(acknowledgedIds.size == jobIds.size) }
                }
            }
            "simulateNetwork" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val isAvailable = args["isAvailable"] as? Boolean ?: true
                TransferService.sharedNetworkChecker?.simulatedValidated = isAvailable
                scheduler.send(SchedulerEvent.NetworkChanged(isAvailable = isAvailable, wasOffline = true))
                result.success(true)
            }
            "getJobFileInfo" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String ?: ""
                // build 138: the DONE branch reads transfer.db and the other
                // branches stat / SHA-256 the whole .part file, so the entire
                // lookup runs on IO; the main thread only delivers the reply.
                channelScope.launch(Dispatchers.IO) {
                    val transfersDir = java.io.File(context.filesDir, "transfers")
                    val partFile = java.io.File(transfersDir, "$jobId.part")
                    val job = scheduler.store.getJob(jobId)

                    if (job != null && job.state == JobState.DONE) {
                        val mId = job.mediaId
                        val readProv = if (mId != null && job.provenanceStatus == "embedded") {
                            runCatching {
                                MediaStorePublisher(context).openSeekableInput(mId).use { seekable ->
                                    com.james.easysave.provenance.ProvenanceReader.readProvenance(seekable)
                                }
                            }.getOrNull()
                        } else null
                        val info = mapOf(
                            "exists" to true,
                            "mediaId" to job.mediaId,
                            "title" to job.title,
                            "size" to job.fileSize,
                            "md5" to job.md5,
                            "partSha256" to job.partSha256,
                            "sha256" to (job.partSha256 ?: ""),
                            "provenanceStatus" to job.provenanceStatus,
                            "readbackMatch" to job.readbackMatch,
                            "pairId" to job.pairId,
                            "readbackAssetId" to readProv?.assetId,
                            "readbackPlatform" to readProv?.platform,
                            "readbackPairId" to readProv?.pairId,
                            "readbackSourceId" to readProv?.sourceId,
                            "readbackItemIndex" to readProv?.itemIndex,
                        )
                        mainHandler.post { result.success(info) }
                    } else if (!partFile.exists()) {
                        mainHandler.post { result.success(mapOf("exists" to false)) }
                    } else {
                        val size = partFile.length()
                        val sha256 = try {
                            val md = java.security.MessageDigest.getInstance("SHA-256")
                            partFile.inputStream().use { stream ->
                                val buf = ByteArray(8192)
                                var read: Int
                                while (stream.read(buf).also { read = it } > 0) {
                                    md.update(buf, 0, read)
                                }
                            }
                            md.digest().joinToString("") { "%02x".format(it) }
                        } catch (t: Throwable) {
                            "error: ${t.message}"
                        }
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "exists" to true,
                                    "size" to size,
                                    "sha256" to sha256,
                                    "partSha256" to sha256,
                                    "path" to partFile.absolutePath,
                                )
                            )
                        }
                    }
                }
            }
            "computeMediaSha256" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String ?: ""
                val mediaId = args["mediaId"] as? String
                channelScope.launch(Dispatchers.IO) {
                    try {
                        val sha256 = if (!mediaId.isNullOrBlank()) {
                            val publisher = scheduler.publisher ?: MediaStorePublisher(context)
                            val md = java.security.MessageDigest.getInstance("SHA-256")
                            val buf = ByteArray(65536)
                            publisher.openSeekableInput(mediaId).use { input ->
                                input.seek(0)
                                while (true) {
                                    val n = input.read(buf, 0, buf.size)
                                    if (n <= 0) break
                                    md.update(buf, 0, n)
                                }
                            }
                            md.digest().joinToString("") { "%02x".format(it) }
                        } else {
                            val transfersDir = java.io.File(context.filesDir, "transfers")
                            val partFile = java.io.File(transfersDir, "$jobId.part")
                            if (!partFile.exists()) {
                                null
                            } else {
                                val md = java.security.MessageDigest.getInstance("SHA-256")
                                val buf = ByteArray(65536)
                                partFile.inputStream().use { stream ->
                                    var read: Int
                                    while (stream.read(buf).also { read = it } > 0) {
                                        md.update(buf, 0, read)
                                    }
                                }
                                md.digest().joinToString("") { "%02x".format(it) }
                            }
                        }
                        mainHandler.post {
                            result.success(sha256 ?: "")
                        }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("COMPUTE_FAILED", t.message, null)
                        }
                    }
                }
            }
            "openInGallery" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val mediaId = args["mediaId"] as? String ?: ""
                val mime = args["mime"] as? String ?: "*/*"
                if (mediaId.isBlank()) {
                    result.error("INVALID_ARGUMENT", "mediaId is blank", null)
                } else {
                    try {
                        val uri = if (mediaId.startsWith("content://")) {
                            android.net.Uri.parse(mediaId)
                        } else {
                            val collection = if (mime.startsWith("video/")) {
                                android.provider.MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                            } else {
                                android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                            }
                            android.net.Uri.withAppendedPath(collection, mediaId)
                        }
                        val intent = android.content.Intent(android.content.Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, mime)
                            addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK or android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        context.startActivity(intent)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error("OPEN_FAILED", t.message, null)
                    }
                }
            }
            "deleteJobFile" -> {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val jobId = args["jobId"] as? String ?: ""
                // build 138: deleting a multi-hundred-MB .part file is disk IO;
                // run it on IO so the main thread never waits on it.
                channelScope.launch(Dispatchers.IO) {
                    val transfersDir = java.io.File(context.filesDir, "transfers")
                    val partFile = java.io.File(transfersDir, "$jobId.part")
                    val metaFile = java.io.File(transfersDir, "$jobId.meta")
                    val d1 = partFile.delete()
                    val d2 = metaFile.delete()
                    TransferParamsRegistry.remove(jobId)
                    mainHandler.post { result.success(d1 || d2 || !partFile.exists()) }
                }
            }
            else -> result.notImplemented()
        }
    }

    fun broadcastEvent(event: TransferEvent) {
        val payload = when (event) {
            is TransferEvent.StateChanged -> event.toMap()
            is TransferEvent.Progress -> event.toMap()
            is TransferEvent.Completed -> event.toMap()
            is TransferEvent.ReresolveRequired -> event.toMap()
        }
        mainHandler.post {
            for (sink in eventSinks) {
                try {
                    sink.success(payload)
                } catch (t: Throwable) {
                    // build 113: dead sink removed from the process-level
                    // registry so a Dart re-subscribe can install a fresh one.
                    eventSinks.remove(sink)
                    TransferLog.w("event_bridge sink_dropped type=${event::class.simpleName} error=${t.javaClass.simpleName} remaining=${eventSinks.size}")
                }
            }
        }
    }
}
