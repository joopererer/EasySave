package com.james.easysave.drive

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import com.james.easysave.C2paStoragePolicy
import com.james.easysave.MediaStoreBridge
import com.james.easysave.ProvenancePairWriter
import com.james.easysave.transfer.AndroidNetworkCapabilityChecker
import com.james.easysave.transfer.TransferService
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeoutOrNull
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Formal Flutter <-> Kotlin bridge for Google Drive upload queue (P1-2 / P1-3).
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

    /**
     * Channel-contract test hook: when set, the auto-enqueue started from the
     * real `ackHistoryWritten` handler dispatches through these instead of
     * the production scheduler / TransferService. Never set in production.
     */
    @Volatile
    var autoEnqueueHooksForTesting: Pair<(Context) -> Unit, (List<DriveUploadJob>) -> Int>? = null

    @Volatile
    private var sharedScheduler: DriveUploadScheduler? = null
    @Volatile private var sharedThumbnails: DriveCloudThumbnails? = null
    @Volatile private var sharedFreedThumbs: FreedThumbStore? = null
    @Volatile private var sharedViewCache: DriveViewCache? = null

    fun getSchedulerOrNull(): DriveUploadScheduler? = sharedScheduler

    @Volatile
    private var startupReconcileStarted = false

    /**
     * build 110: after an upgrade the first pass must be a full baseline even
     * when the 6-hour throttle says otherwise — the local `done` records of
     * build 106 "清除已完成" are gone and only Drive knows which files are
     * backed up. [DriveChangesReconciler.RECONCILE_EPOCH] makes the reconciler
     * run that baseline exactly once; this entry point just kicks it off in the
     * background without needing a Flutter engine.
     */
    @Synchronized
    fun maybeRunStartupReconcile(context: Context) {
        if (startupReconcileStarted) return
        val checker = TransferService.sharedNetworkChecker ?: AndroidNetworkCapabilityChecker(context.applicationContext)
        if (!checker.isDefaultNetworkValidated()) return
        startupReconcileStarted = true
        val appContext = context.applicationContext
        scope.launch(Dispatchers.IO) {
            try {
                val auth = DriveAuthManager.getInstance(appContext)
                if (!auth.isSignedIn() || !auth.hasDriveScopeCached() || auth.needsReauth()) return@launch
                runReconcile(appContext, force = false)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                startupReconcileStarted = false
                throw cancelled
            } catch (_: Exception) {
                startupReconcileStarted = false
                if (!checker.isDefaultNetworkValidated()) {
                    DriveLog.d("[DRIVE] startup_reconcile state=waiting_network")
                }
            }
        }
    }

    /** Persists post-level metadata carried by `ackHistoryWritten` (build 110). */
    fun recordPostMeta(context: Context, posts: List<DrivePostMeta>) {
        if (posts.isEmpty()) return
        try {
            val store = DriveUploadStore(context.applicationContext)
            for (meta in posts) {
                if (meta.platform.isBlank() || meta.postId.isBlank()) continue
                store.upsertPostMeta(meta)
            }
        } catch (_: Throwable) {
        }
    }

    /**
     * v1.15 P2-0a: marks whole-post local deletion in `drive_posts` (when the
     * user deletes local records without deleting Drive backups) and queues
     * `kind=post` (`content_changed`) to write `"localDeleted": true` into the
     * cloud post JSON.
     */
    suspend fun markPostsLocalDeleted(
        context: Context,
        posts: List<Pair<String, String>>,
        nowMs: Long = System.currentTimeMillis(),
        enqueuePostJson: Boolean = true,
        storeOverride: DriveUploadStore? = null,
        schedulerOverride: DriveUploadScheduler? = null,
        checkAuth: (() -> Boolean)? = null,
        startServiceFn: ((Context) -> Unit)? = null,
        enqueuePostJsonFn: ((String, String, String) -> Boolean)? = null,
    ): Pair<Int, Int> {
        if (posts.isEmpty()) return 0 to 0
        val appContext = context.applicationContext
        val store = storeOverride ?: DriveUploadStore(appContext)
        val sched = if (enqueuePostJsonFn == null) {
            (schedulerOverride ?: getOrCreateScheduler(appContext)).also { it.awaitActorIdle() }
        } else {
            schedulerOverride
        }
        val jobsByPost = (sched?.jobs?.values?.toList() ?: store.getAllJobs())
            .filter {
                it.kind == DriveUploadJob.KIND_MEDIA && it.inCloud
            }
            .groupBy { "${it.platform.trim().lowercase()}:${it.postId.trim()}" }
        val authOk = checkAuth?.invoke() ?: run {
            val auth = DriveAuthManager.getInstance(appContext)
            auth.isSignedIn() && auth.hasDriveScopeCached() && !auth.needsReauth()
        }
        val hidden = setDeletedMissing(store, sched, posts, emptyList(), deleted = true)
        if (hidden > 0) DriveLog.missingHidden(hidden)

        var marked = 0
        var enqueued = 0
        val seen = HashSet<String>()
        for ((rawPlatform, rawPostId) in posts) {
            val platform = rawPlatform.trim().lowercase()
            val postId = rawPostId.trim()
            if (platform !in DriveUploadScheduler.ALLOWED_PLATFORMS || postId.isEmpty()) continue
            val postKey = NativePostJsonBuilder.postKey(platform, postId)
            if (!seen.add(postKey)) continue
            val hasMedia = jobsByPost[postKey]?.isNotEmpty() == true
            val hasMeta = store.getPostMeta(postKey) != null
            if (!hasMedia && !hasMeta) continue
            if (store.markPostLocalDeleted(postKey, platform, postId, nowMs)) {
                marked++
                if (enqueuePostJson && authOk) {
                    val q = enqueuePostJsonFn?.invoke(platform, postId, "content_changed")
                        ?: sched?.enqueuePostJson(platform, postId, "content_changed")
                        ?: false
                    if (q) enqueued++
                }
            }
        }
        if (enqueued > 0) {
            (startServiceFn ?: { ctx -> TransferService.startService(ctx) })(appContext)
        }
        DriveLog.d("[DRIVE] post_local_deleted marked=$marked enqueued=$enqueued")
        return marked to enqueued
    }

    /** Hides the missing backups of [posts] and [assetIds] from the queue, or shows them again. */
    private fun setDeletedMissing(
        store: DriveUploadStore,
        sched: DriveUploadScheduler?,
        posts: List<Pair<String, String>>,
        assetIds: Collection<String>,
        deleted: Boolean,
    ): Int {
        val keys = posts.mapTo(HashSet()) { (platform, postId) -> NativePostJsonBuilder.postKey(platform, postId) }
        val targets = (sched?.jobs?.values?.toList() ?: store.getAllJobs()).filter {
            it.state == DriveJobState.CLOUD_MISSING &&
                (it.assetId in assetIds ||
                    // An undo brings the post back, not a file that was deleted on its own.
                    NativePostJsonBuilder.postKey(it.platform, it.postId) in keys && (deleted || it.localDeletedAt == null))
        }
        if (targets.isEmpty()) return 0
        if (sched != null) return sched.setDeletedMissing(targets.map { it.assetId }, deleted)
        return targets.mapNotNull { it.withDeletedMissing(deleted) }.onEach(store::upsertJob).size
    }

    /**
     * v1.15 P2-0a: clears `localDeleted` markers on whole posts (e.g. SnackBar undo)
     * and queues `content_changed` post JSON rewrites for any affected posts.
     */
    suspend fun clearPostsLocalDeleted(
        context: Context,
        posts: List<Pair<String, String>>,
        assetIds: Collection<String> = emptyList(),
        storeOverride: DriveUploadStore? = null,
        schedulerOverride: DriveUploadScheduler? = null,
        checkAuth: (() -> Boolean)? = null,
        startServiceFn: ((Context) -> Unit)? = null,
        enqueuePostJsonFn: ((String, String, String) -> Boolean)? = null,
    ): Pair<Int, Int> {
        if (posts.isEmpty() && assetIds.isEmpty()) return 0 to 0
        val appContext = context.applicationContext
        val store = storeOverride ?: DriveUploadStore(appContext)
        val sched = if (enqueuePostJsonFn == null) {
            (schedulerOverride ?: getOrCreateScheduler(appContext)).also { it.awaitActorIdle() }
        } else {
            schedulerOverride
        }
        setDeletedMissing(store, sched, posts, assetIds, deleted = false)
        val clearedPosts = LinkedHashMap<String, Pair<String, String>>()
        for ((rawPlatform, rawPostId) in posts) {
            val platform = rawPlatform.trim().lowercase()
            val postId = rawPostId.trim()
            if (platform !in DriveUploadScheduler.ALLOWED_PLATFORMS || postId.isEmpty()) continue
            val postKey = NativePostJsonBuilder.postKey(platform, postId)
            if (store.clearPostLocalDeleted(postKey)) {
                clearedPosts[postKey] = platform to postId
            }
        }
        val cleanAssetIds = assetIds.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (cleanAssetIds.isNotEmpty()) {
            val jobsCleared = store.clearLocalDeleted(cleanAssetIds)
            for (assetId in cleanAssetIds) {
                val cur = sched?.jobs?.get(assetId) ?: store.getJob(assetId)
                if (cur != null && (jobsCleared > 0 || cur.localDeletedAt != null)) {
                    if (cur.localDeletedAt != null) {
                        sched?.jobs?.set(assetId, cur.copy(localDeletedAt = null))
                    }
                    val postKey = NativePostJsonBuilder.postKey(cur.platform, cur.postId)
                    clearedPosts[postKey] = cur.platform.trim().lowercase() to cur.postId.trim()
                }
            }
        }
        if (clearedPosts.isEmpty()) return 0 to 0

        val authOk = checkAuth?.invoke() ?: run {
            val auth = DriveAuthManager.getInstance(appContext)
            auth.isSignedIn() && auth.hasDriveScopeCached() && !auth.needsReauth()
        }
        var enqueued = 0
        if (authOk) {
            for ((platform, postId) in clearedPosts.values) {
                val q = enqueuePostJsonFn?.invoke(platform, postId, "content_changed")
                    ?: sched?.enqueuePostJson(platform, postId, "content_changed")
                    ?: false
                if (q) enqueued++
            }
            if (enqueued > 0) {
                (startServiceFn ?: { ctx -> TransferService.startService(ctx) })(appContext)
            }
        }
        DriveLog.d("[DRIVE] post_local_deleted_cleared posts=${clearedPosts.size} enqueued=$enqueued")
        return clearedPosts.size to enqueued
    }

    /**
     * v1.15 P2-0a: clears any `localDeleted` marker when the same post is
     * re-downloaded and acknowledged (`ackHistoryWritten`), and rewrites cloud JSON.
     */
    suspend fun clearLocalDeletedOnAck(
        context: Context,
        postMetas: List<DrivePostMeta>,
        ackFiles: List<com.james.easysave.transfer.TransferChannels.AckHistoryFile> = emptyList(),
        storeOverride: DriveUploadStore? = null,
        schedulerOverride: DriveUploadScheduler? = null,
        checkAuth: (() -> Boolean)? = null,
        startServiceFn: ((Context) -> Unit)? = null,
        enqueuePostJsonFn: ((String, String, String) -> Boolean)? = null,
    ): Pair<Int, Int> {
        val posts = LinkedHashSet<Pair<String, String>>()
        for (meta in postMetas) {
            val p = meta.platform.trim().lowercase()
            val id = meta.postId.trim()
            if (p.isNotBlank() && id.isNotBlank()) posts.add(p to id)
        }
        val assetIds = mutableListOf<String>()
        for (f in ackFiles) {
            val p = f.platform.trim().lowercase()
            val id = f.postId.trim()
            if (p.isNotBlank() && id.isNotBlank()) {
                posts.add(p to id)
                val role = f.role.trim().ifBlank { "main" }
                assetIds.add(DriveApiClient.buildMediaAssetId(p, id, f.itemIndex, role))
            }
        }
        if (posts.isEmpty() && assetIds.isEmpty()) return 0 to 0
        return clearPostsLocalDeleted(
            context = context,
            posts = posts.toList(),
            assetIds = assetIds,
            storeOverride = storeOverride,
            schedulerOverride = schedulerOverride,
            checkAuth = checkAuth,
            startServiceFn = startServiceFn,
            enqueuePostJsonFn = enqueuePostJsonFn,
        )
    }

    internal fun recordRestoreAck(context: Context, source: com.james.easysave.transfer.DriveRestoreSource, file: com.james.easysave.transfer.TransferChannels.AckHistoryFile): Boolean {
        if (DriveAuthManager.getInstance(context).thumbnailAccountKey() != source.accountKey) return false
        DriveUploadStore(context).use { store ->
            val binding = DriveRestoreLedger(store).recordRestored(source, file) ?: return false
            sharedScheduler?.onRestoreBindingChanged(binding)
            // The post data on Drive also lists what the phone has now.
            if (store.contentLink(binding.assetId)?.originalMd5.equals(binding.md5, ignoreCase = true) &&
                getOrCreateScheduler(context).enqueuePostJson(binding.platform, binding.postId, "content_link")
            ) {
                TransferService.startService(context.applicationContext)
            }
            return true
        }
    }

    fun recordSourceAdded(context: Context, link: ContentLink) {
        try {
            DriveUploadStore(context).use { it.putContentLink(link) }
        } catch (e: android.database.SQLException) {
            // The file is still recognised by leaving the information out.
            DriveLog.w("[DRIVE] content_link state=failed type=${e.javaClass.simpleName}")
            return
        }
        DriveLog.d("[DRIVE] content_link asset=${DriveLog.shortHash(link.assetId)} source=restore")
    }

    internal fun recordRestoreMissing(context: Context, source: com.james.easysave.transfer.DriveRestoreSource) {
        if (DriveAuthManager.getInstance(context).thumbnailAccountKey() != source.accountKey) return
        DriveUploadStore(context).use { store ->
            val binding = DriveRestoreLedger(store).recordMissing(source) ?: return
            getOrCreateScheduler(context).onRestoreBindingChanged(binding)
        }
    }

    /**
     * Native auto-backup trigger called when TransferService history write is acknowledged
     * (works for both main UI and background bubble engines without depending on Dart channels).
     */
    fun maybeAutoEnqueueFromAck(
        context: Context,
        jobIds: List<String>,
        store: com.james.easysave.transfer.TransferStore,
        ackFiles: List<com.james.easysave.transfer.TransferChannels.AckHistoryFile> = emptyList(),
        schedulerOverride: DriveUploadScheduler? = null,
        driveStoreOverride: DriveUploadStore? = null,
        sidecarFinder: ((Context, String) -> Triple<String, String, Long>?)? = null,
        startServiceFn: ((Context) -> Unit)? = null,
        enqueueFn: ((List<DriveUploadJob>) -> Int)? = null,
    ) {
        if (jobIds.isEmpty()) return
        val appContext = context.applicationContext
        val prefs = appContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val autoBackup = prefs.getBoolean("flutter.driveAutoBackup", false)
        if (!autoBackup) {
            DriveLog.autoEnqueue(jobIds.first(), "native", 0, "auto_backup_disabled")
            DriveLog.autoEnqueueDetail(jobIds.first(), jobIds.size, 0, 0, "auto_backup_disabled")
            return
        }
        val auth = DriveAuthManager.getInstance(appContext)
        val connected = auth.isSignedIn() && auth.hasDriveScopeCached() && !auth.needsReauth()
        if (!connected) {
            DriveLog.autoEnqueue(jobIds.first(), "native", 0, "not_connected")
            DriveLog.autoEnqueueDetail(jobIds.first(), jobIds.size, 0, 0, "not_connected")
        }

        val transfersDir = java.io.File(appContext.filesDir, "transfers")
        val driveStore = driveStoreOverride ?: DriveUploadStore(appContext)
        val ackById = ackFiles.associateBy { it.jobId }
        val driveJobs = mutableListOf<DriveUploadJob>()
        val postIds = mutableSetOf<String>()
        val postKeys = mutableSetOf<Pair<String, String>>()
        val saved = mutableListOf<DriveUploadJob>()
        var withMediaId = 0
        var withPlatform = 0
        var alreadyDoneCount = 0

        fun addIfNotAlreadyDone(candidate: DriveUploadJob) {
            val existing = schedulerOverride?.jobs?.get(candidate.assetId)
                ?: driveStore.getJob(candidate.assetId)
            if (existing != null &&
                existing.kind == DriveUploadJob.KIND_MEDIA &&
                (existing.state == DriveJobState.DONE || existing.unchecked) &&
                !existing.driveFileId.isNullOrBlank()
            ) {
                alreadyDoneCount++
                if (existing.mediaId != candidate.mediaId && candidate.mediaId.isNotBlank()) {
                    val refreshed = existing.copy(
                        mediaId = candidate.mediaId,
                        updatedAt = System.currentTimeMillis(),
                    )
                    driveStore.upsertJob(refreshed)
                    schedulerOverride?.jobs?.set(candidate.assetId, refreshed)
                }
                DriveLog.d("[DRIVE] auto_enqueue_skip_done asset=${DriveLog.shortHash(candidate.assetId)}")
                saved.add(candidate)
                return
            }
            driveJobs.add(candidate)
        }

        for (jobId in jobIds) {
            val tJob = store.getJob(jobId)
            val ack = ackById[jobId]
            if (tJob == null && ack == null) continue

            // Prefer the facts carried by the ack itself (the Dart history
            // writer knows platform / postId / itemIndex / role / mediaId for
            // every file it just wrote). transfer.db and <jobId>.meta are only
            // fallbacks for the paths that never produce an ack payload.
            val mediaId = (ack?.mediaId?.takeIf { it.isNotBlank() } ?: tJob?.mediaId)?.trim().orEmpty()
            if (mediaId.isEmpty()) continue
            withMediaId++

            var platform = (ack?.platform?.takeIf { it.isNotBlank() } ?: tJob?.platform)?.trim()?.lowercase().orEmpty()
            var postId = (ack?.postId?.takeIf { it.isNotBlank() } ?: tJob?.postId)?.trim().orEmpty()
            var itemIndex = ack?.itemIndex ?: tJob?.itemIndex ?: 1
            var metaMime = ack?.mimeType?.takeIf { it.isNotBlank() }
                ?: tJob?.mime?.takeIf { it.isNotBlank() }

            if (platform.isEmpty() || postId.isEmpty()) {
                val metaFile = java.io.File(transfersDir, "$jobId.meta")
                val meta = com.james.easysave.transfer.TransferMeta.read(metaFile)
                val prov = meta?.provenance
                if (platform.isEmpty()) {
                    platform = (prov?.get("platform") as? String)?.trim()?.lowercase().orEmpty()
                        .ifEmpty { ((prov?.get("source") as? Map<*, *>)?.get("platform") as? String)?.trim()?.lowercase().orEmpty() }
                }
                if (postId.isEmpty()) {
                    postId = (prov?.get("sourceId") as? String)?.trim().orEmpty()
                        .ifEmpty { ((prov?.get("source") as? Map<*, *>)?.get("id") as? String)?.trim().orEmpty() }
                }
                if (itemIndex == 1) {
                    itemIndex = (prov?.get("itemIndex") as? Number)?.toInt() ?: 1
                }
                if (metaMime == null) {
                    metaMime = meta?.mime?.takeIf { it.isNotBlank() }
                }
            }

            if (platform !in DriveUploadScheduler.ALLOWED_PLATFORMS || postId.isBlank()) {
                continue
            }
            withPlatform++
            postIds.add(postId)
            postKeys.add(platform to postId)
            val role = ack?.role?.takeIf { it.isNotBlank() }
                ?: if (!tJob?.pairId.isNullOrBlank() && (metaMime?.startsWith("video/") == true || tJob?.category == com.james.easysave.transfer.JobCategory.LARGE_FILE)) "live_video" else "main"
            val mimeType = metaMime
                ?: if (tJob?.category == com.james.easysave.transfer.JobCategory.IMAGE || role == "main") "image/jpeg" else "video/mp4"
            val assetId = DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, role)
            val fileName = ack?.fileName?.takeIf { it.isNotBlank() }
                ?: tJob?.title?.takeIf { it.isNotBlank() }
                ?: "${postId}_$itemIndex"
            val downloadedAt = ack?.downloadedAt?.takeIf { it > 0L }
                ?: tJob?.createdAt?.takeIf { it > 0L }
                ?: System.currentTimeMillis()
            val expectedSize = ack?.expectedSize?.takeIf { it > 0L }
                ?: tJob?.fileSize
                ?: 0L
            addIfNotAlreadyDone(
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
                ),
            )
            DriveLog.badgeKey(
                postId,
                "platform=$platform postId=$postId itemIndex=$itemIndex role=$role",
                assetId,
                true,
            )
            if (role == "main") {
                val sidecar = (sidecarFinder ?: ::findSidecarMedia)(appContext, mediaId)
                if (sidecar != null) {
                    val (xmpMediaId, xmpName, xmpSize) = sidecar
                    addIfNotAlreadyDone(
                        DriveUploadJob(
                            assetId = DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, "xmp"),
                            mediaId = xmpMediaId,
                            platform = platform,
                            postId = postId,
                            itemIndex = itemIndex,
                            role = "xmp",
                            fileName = xmpName,
                            mimeType = "application/rdf+xml",
                            downloadedAt = downloadedAt,
                            expectedSize = xmpSize,
                        ),
                    )
                }
            }
        }

        // The record alone does not prove a backup once the post had a delete
        // task. Only the scheduler sees those: it asks Drive, or waits until it can.
        val checker = schedulerOverride
            ?: if (enqueueFn == null && autoEnqueueHooksForTesting == null) getOrCreateScheduler(appContext) else null
        if (checker != null) {
            for ((platform, postId) in postKeys) checker.cancelDeletes(platform, postId)
            if (saved.isNotEmpty()) checker.enqueue(saved, known = true)
        }
        if (!connected) return

        val postLabel = postIds.firstOrNull() ?: jobIds.first()
        val ackCount = jobIds.count { ackById[it] != null }
        if (driveJobs.isEmpty()) {
            val detailReason = when {
                alreadyDoneCount > 0 -> "already_backed_up"
                withMediaId == 0 -> "missing_media_id"
                withPlatform == 0 -> "missing_platform_or_post_id"
                else -> "no_eligible_media"
            }
            DriveLog.autoEnqueueDetail(postLabel, jobIds.size, withMediaId, withPlatform, detailReason, ackCount)
            DriveLog.autoEnqueue(
                postLabel,
                "native",
                0,
                if (alreadyDoneCount > 0) "already_backed_up" else "no_eligible_media",
            )
            return
        }
        val testHooks = autoEnqueueHooksForTesting
        // P1-4: reconcile with Drive before auto-backup starts (6h throttle lives
        // in the native reconciler). Fire-and-forget; never blocks the enqueue.
        if (testHooks == null) {
            scope.launch(Dispatchers.IO) {
                try {
                    runReconcile(appContext, force = false)
                } catch (_: Throwable) {
                }
            }
        }
        (testHooks?.first ?: (startServiceFn ?: { ctx -> TransferService.startService(ctx) }))(appContext)
        val enqueued = when {
            testHooks != null -> testHooks.second(driveJobs)
            enqueueFn != null -> enqueueFn(driveJobs)
            else -> {
                val sched = schedulerOverride ?: getOrCreateScheduler(appContext)
                sched.enqueue(driveJobs)
            }
        }
        DriveLog.autoEnqueueDetail(postLabel, jobIds.size, withMediaId, withPlatform, "enqueued", ackCount)
        DriveLog.autoEnqueue(postLabel, "native", enqueued, "none")
    }

    private val tagMutex = Mutex()

    private suspend fun scanTags(
        context: Context, scheduler: DriveUploadScheduler, keys: Set<String>? = null,
        enqueue: Boolean = true,
    ): Map<String, Int> = tagMutex.withLock {
        scheduler.awaitActorIdle()
        val status = checkNotNull(scheduler.postTags).scan(scheduler, keys, enqueue)
        if (status.getValue("queued") > 0) {
            scheduler.awaitActorIdle()
            TransferService.startService(context.applicationContext)
        }
        status
    }

    private fun reconcileTags(context: Context, scheduler: DriveUploadScheduler) {
        scope.launch(Dispatchers.IO) {
            try {
                scanTags(context, scheduler)
            } catch (_: Exception) {
                DriveLog.w("[DRIVE] tags_reconcile_failed")
            }
        }
    }

    private val reconcileMutex = Mutex()

    private suspend fun runReconcile(context: Context, force: Boolean): ReconcileResult =
        reconcileMutex.withLock { reconcileLocked(context, force) }

    private fun resolveSource(context: Context, mediaId: String): ResolvedDriveSource? =
        MediaStoreBridge.resolvePresentMedia(context, mediaId)?.let {
            ResolvedDriveSource(
                source = ContentUriUploadSource(context.contentResolver, it.uri, it.size),
                size = it.size,
                mimeType = it.mimeType,
                fileName = it.displayName,
                modifiedAt = it.modifiedAt,
            )
        }

    /** In the background; whatever is left is taken up again after the next reconciliation. */
    private fun checkAdopted(context: Context, scheduler: DriveUploadScheduler) {
        scope.launch(Dispatchers.IO) {
            try {
                val store = DriveUploadStore(context)
                val changed = DriveAdoptionCheck(store, scheduler, { resolveSource(context, it) }, {
                    com.james.easysave.AutoFree.conditions(context, "check").let {
                        it["batteryLow"] == true && it["charging"] != true
                    }
                }).run()
                if (changed) broadcastSnapshotChanged()
                DriveLegacyCheck(
                    store, scheduler, { resolveSource(context, it) }, { legacyPause(context, scheduler) },
                    onSettled = ::broadcastSnapshotChanged,
                ).run()
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                DriveLog.w("[DRIVE] adoption_check failed type=${e.javaClass.simpleName}")
            }
        }
    }

    /** Why the comparison of old backups has to wait, or null. */
    private fun legacyPause(context: Context, scheduler: DriveUploadScheduler): String? {
        val power = com.james.easysave.AutoFree.conditions(context, "check")
        return when {
            scheduler.isBusy() || TransferService.isDownloading() -> "transfer"
            power["batteryLow"] == true && power["charging"] != true -> "battery"
            else -> null
        }
    }

    private fun broadcastSnapshotChanged() = broadcastEvent(
        DriveUploadProgressEvent(
            type = "snapshot_changed",
            assetId = "",
            state = DriveJobState.DONE,
            uploadedBytes = 0L,
            totalBytes = 0L,
        ),
    )

    private suspend fun reconcileLocked(context: Context, force: Boolean): ReconcileResult {
        val appContext = context.applicationContext
        val store = DriveUploadStore(appContext)
        val transferStore = com.james.easysave.transfer.TransferStore(appContext)
        val sched = getOrCreateScheduler(appContext)
        val auth = DriveAuthManager.getInstance(appContext)
        val prefs = appContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        // build 111: the Flutter history catalog (easysave_history.db) is the
        // source of truth for Drive -> local matching — it covers every post
        // ever downloaded, including the pre-transfer.db ones whose rows are
        // long gone. transfer.db stays the fallback for fresh downloads where
        // the live-photo pairing / sidecar facts are more precise.
        val historyCatalog = DriveHistoryCatalog(
            sourceFactory = { SqliteHistoryCatalogSource(appContext) },
            sidecarResolver = { mainMediaId, savedAt ->
                findSidecarMedia(appContext, mainMediaId)?.let { (mediaId, name, size) ->
                    LocalMediaFacts(
                        mediaId = mediaId,
                        size = size,
                        md5 = null,
                        fileName = name,
                        mimeType = "application/rdf+xml",
                        downloadedAt = savedAt,
                    )
                }
            },
        )
        val reconciler = DriveChangesReconciler(
            api = DriveApiClient(),
            tokenProvider = auth.tokenProvider(appContext),
            jobStore = store,
            scheduler = sched,
            mediaResolver = { resolveSource(appContext, it) },
            prefs = SharedPreferencesReconcilePrefs(
                appContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE),
            ),
            autoBackup = { prefs.getBoolean("flutter.driveAutoBackup", false) },
            // Drive -> local: history catalog first, transfer.db fallback. The
            // lookup result keeps postKnown so the baseline log can split the
            // orphan reasons (no_post / no_item).
            localFacts = { platform, postId, itemIndex, role ->
                val viaCatalog = historyCatalog.lookup(platform, postId, itemIndex, role)
                if (viaCatalog.facts != null) {
                    viaCatalog
                } else {
                    val viaTransfer = resolveLocalMediaFacts(
                        appContext,
                        transferStore,
                        platform,
                        postId,
                        itemIndex,
                        role,
                    )
                    if (viaTransfer != null) LocalMediaLookup(facts = viaTransfer, postKnown = true) else viaCatalog
                }
            },
            postJsonEnqueue = { posts, reason ->
                var queued = 0
                for ((platform, postId) in posts) {
                    if (sched.enqueuePostJson(platform, postId, reason)) queued++
                }
                if (queued > 0) TransferService.startService(appContext)
                queued
            },
            catalogCache = store,
            isLocalDeleted = { job ->
                job.localDeletedAt != null ||
                    historyCatalog.isLocallyDeleted(job.platform, job.postId, job.itemIndex, job.role)
            },
        )
        val res = try {
            reconciler.reconcile(force = force)
        } finally {
            reconcileTags(appContext, sched)
        }
        checkAdopted(appContext, sched)
        if (res.adopted > 0 || res.mode == "baseline") {
            // Adopted / restored records change what every badge should show.
            // Tell any live engine to pull a fresh snapshot right away instead of
            // waiting for the next unrelated refresh.
            broadcastEvent(
                DriveUploadProgressEvent(
                    type = "snapshot_changed",
                    assetId = "",
                    state = DriveJobState.DONE,
                    uploadedBytes = 0L,
                    totalBytes = 0L,
                ),
            )
        }
        return res
    }

    /**
     * Resolves the local file behind a Drive asset id from the native history.
     * Returns null when the post / file is unknown, so the baseline only counts
     * it as an orphan instead of inventing a record.
     */
    private fun resolveLocalMediaFacts(
        context: Context,
        transferStore: com.james.easysave.transfer.TransferStore,
        platform: String,
        postId: String,
        itemIndex: Int,
        role: String,
    ): LocalMediaFacts? {
        val candidates = try {
            transferStore.getAllJobs().filter {
                it.platform?.trim()?.lowercase() == platform &&
                    it.postId?.trim() == postId &&
                    it.itemIndex == itemIndex &&
                    !it.mediaId.isNullOrBlank()
            }
        } catch (_: Throwable) {
            emptyList()
        }
        if (candidates.isEmpty()) return null

        fun factsOf(job: com.james.easysave.transfer.TransferJob): LocalMediaFacts = LocalMediaFacts(
            mediaId = job.mediaId!!,
            size = job.fileSize,
            md5 = job.md5?.takeIf { it.isNotBlank() },
            fileName = job.title?.takeIf { it.isNotBlank() } ?: "${postId}_$itemIndex",
            mimeType = job.mime?.takeIf { it.isNotBlank() }
                ?: if (job.category == com.james.easysave.transfer.JobCategory.IMAGE) "image/jpeg" else "video/mp4",
            downloadedAt = job.createdAt,
        )

        val main = candidates.firstOrNull { it.pairId.isNullOrBlank() }
            ?: candidates.firstOrNull { it.mime?.startsWith("image/") == true }
            ?: candidates.first()

        if (role == "xmp") {
            // The sidecar has no transfer row of its own: it is found next to
            // its main file in Download/EasySave/.
            val sidecar = findSidecarMedia(context, main.mediaId!!) ?: return null
            return LocalMediaFacts(
                mediaId = sidecar.first,
                size = sidecar.third,
                md5 = null,
                fileName = sidecar.second,
                mimeType = "application/rdf+xml",
                downloadedAt = main.createdAt,
            )
        }
        if (role == "live_video") {
            val video = candidates.firstOrNull {
                !it.pairId.isNullOrBlank() && it.mime?.startsWith("video/") == true
            } ?: candidates.firstOrNull { it.mime?.startsWith("video/") == true }
            if (video != null) return factsOf(video)
        }
        return factsOf(main)
    }


    @Synchronized
    fun getOrCreateScheduler(context: Context): DriveUploadScheduler {
        sharedScheduler?.let { return it }
        val appContext = context.applicationContext
        val store = DriveUploadStore(appContext)
        val auth = DriveAuthManager.getInstance(appContext)
        val checker = TransferService.sharedNetworkChecker ?: AndroidNetworkCapabilityChecker(appContext).also {
            TransferService.sharedNetworkChecker = it
        }
        val prefs = appContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val initialWifiOnly = prefs.getBoolean("flutter.driveWifiOnly", true)
        val transferStore = com.james.easysave.transfer.TransferStore(appContext)
        val freedThumbs = FreedThumbStore(
            directory = java.io.File(appContext.filesDir, "freed_thumbs"),
            cloudOnlyHashesProvider = { FreedThumbStore.readCloudOnlyAssetHashes(appContext) },
        )
        sharedFreedThumbs = freedThumbs
        val thumbnails = DriveCloudThumbnails(
            appContext, store, DriveApiClient(), auth.tokenProvider(appContext), checker,
            auth::thumbnailAccountKey,
            { sharedScheduler?.wifiOnly ?: initialWifiOnly },
            freedThumbs = freedThumbs,
        )
        val tags = DrivePostTags(
            DriveHistoryCatalog(sourceFactory = { SqliteHistoryCatalogSource(appContext) }), store,
        ) {
            prefs.getBoolean("flutter.driveAutoBackup", false) &&
                auth.isSignedIn() && auth.hasDriveScopeCached() && !auth.needsReauth()
        }
        val postJsonBuilder = NativePostJsonBuilder(
            jobStore = store,
            postMetaStore = store,
            transferJobsProvider = { transferStore.getAllJobs() },
            thumbIdFor = thumbnails::uploadedThumbId,
        )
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
            eventListener = { event ->
                if (event.state == DriveJobState.WAITING_WIFI || event.state == DriveJobState.WAITING_NETWORK) {
                    DriveWaitingUploads.request(
                        appContext,
                        event.state == DriveJobState.WAITING_WIFI || (sharedScheduler?.wifiOnly ?: initialWifiOnly),
                    )
                }
                broadcastEvent(event)
                TransferService.instance?.onDriveEvent(event)
            },
            onIdleChanged = { _ ->
                TransferService.instance?.checkCombinedIdle()
            },
            initialWifiOnly = initialWifiOnly,
            uploadAccountKey = auth::thumbnailAccountKey,
            postTags = tags,
            postJsonBuilder = { platform, postId ->
                postJsonBuilder.build(platform, postId, tags.forWrite("$platform:$postId"))
            },
            thumbsPending = { platform, postId ->
                // Thumbnails are made by the service (startDriveMaintenance).
                TransferService.instance != null && thumbnails.pending(
                    sharedScheduler?.jobs?.values?.filter { it.platform == platform && it.postId == postId }.orEmpty(),
                )
            },
        )
        scheduler.restoreFromStore()
        sharedScheduler = scheduler
        sharedThumbnails = thumbnails
        reconcileTags(appContext, scheduler)
        return scheduler
    }

    fun startDriveMaintenance(context: Context, owner: CoroutineScope) {
        val appContext = context.applicationContext
        val scheduler = getOrCreateScheduler(appContext)
        val thumbnails = sharedThumbnails ?: return
        val auth = DriveAuthManager.getInstance(appContext)
        val checker = TransferService.sharedNetworkChecker ?: AndroidNetworkCapabilityChecker(appContext)
        owner.launch(Dispatchers.IO) {
            var waitMs = 5_000L
            while (isActive) {
                // A post file that waits for its thumbnails ends the pause.
                withTimeoutOrNull(waitMs) { scheduler.holdSignal.receive() }
                waitMs = 5_000L
                if (!auth.hasDriveScopeCached() || auth.needsReauth()) continue
                if (scheduler.hasOtherWork()) continue
                val uploaded = try {
                    thumbnails.backfillOne(
                        preferred = { scheduler.isHeld(NativePostJsonBuilder.postAssetId(it.platform, it.postId)) },
                    ) { job ->
                        scheduler.enqueuePostJson(job.platform, job.postId, "cloud_thumb")
                    }
                } catch (_: java.io.IOException) {
                    DriveLog.d("[DRIVE] cloud_thumb state=waiting_retry")
                    false
                }
                if (!uploaded) waitMs = 60_000L
            }
        }
        owner.launch(Dispatchers.IO) {
            DriveUploadStore(appContext).use { store ->
                val migration = DriveLayoutMigration(DriveApiClient(), auth.tokenProvider(appContext), store)
                while (isActive) {
                    val ready = auth.isSignedIn() && auth.hasDriveScopeCached() &&
                        !auth.needsReauth() && checker.isDefaultNetworkValidated() &&
                        (!scheduler.wifiOnly || checker.isDefaultNetworkUnmetered())
                    val clean = ready && migration.run()
                    delay(if (clean) 6 * 60 * 60 * 1000L else 60 * 1000L)
                }
            }
        }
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

    private fun findSidecarMedia(context: Context, mainMediaId: String): Triple<String, String, Long>? {
        if (Build.VERSION.SDK_INT < 29) return null
        val resolver = context.contentResolver
        val mainIdLong = mainMediaId.toLongOrNull() ?: return null
        val mediaName = resolver.query(
            MediaStore.Files.getContentUri("external"),
            arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH),
            "${MediaStore.MediaColumns._ID} = ?",
            arrayOf(mainIdLong.toString()),
            null,
        )?.use { c ->
            if (c.moveToFirst() && c.getString(1) == C2paStoragePolicy.RELATIVE_PATH) c.getString(0) else null
        } ?: return null

        val xmpName = ProvenancePairWriter.sidecarName(mediaName)
        return resolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.SIZE),
            "${MediaStore.MediaColumns.DISPLAY_NAME} = ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} = ?",
            arrayOf(xmpName, C2paStoragePolicy.RELATIVE_PATH),
            null,
        )?.use { c ->
            if (c.moveToFirst()) {
                Triple(c.getLong(0).toString(), xmpName, c.getLong(1))
            } else {
                null
            }
        }
    }

    /**
     * For an engine that only looks: creating the scheduler would resume
     * uploads, so the snapshot comes from the store unless one is running.
     */
    fun registerReadOnly(context: Context, messenger: BinaryMessenger) {
        val appContext = context.applicationContext
        MethodChannel(messenger, METHOD_CHANNEL_NAME).setMethodCallHandler { call, result ->
            if (call.method == "snapshot") {
                scope.launch(Dispatchers.IO) {
                    val jobs = try {
                        sharedScheduler?.snapshot()
                            ?: DriveUploadStore(appContext).use { it.getAllJobs() }
                    } catch (_: Exception) {
                        null
                    }
                    val list = jobs?.map { jobToMap(it, appContext) }
                    mainHandler.post {
                        if (list == null) result.error("snapshot_failed", null, null)
                        else result.success(list)
                    }
                }
            } else if (!handleReadOnlyCall(appContext, call, result)) {
                result.notImplemented()
            }
        }
        DrivePrototypeBridge.registerAuthState(appContext, messenger)
    }

    /** Calls that touch neither the queue nor its scheduler. */
    private fun handleReadOnlyCall(context: Context, call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "verifyDriveFiles" -> {
                val appContext = context.applicationContext
                val fileIds = ((call.arguments as? Map<*, *>)?.get("fileIds") as? List<*>)
                    ?.mapNotNull { (it as? String)?.trim()?.takeIf { s -> s.isNotEmpty() } }
                    ?: emptyList()
                scope.launch(Dispatchers.IO) {
                    if (fileIds.isEmpty()) {
                        mainHandler.post { result.success(emptyList<Map<String, Any?>>()) }
                        return@launch
                    }
                    val api = DriveApiClient()
                    val tokens = DriveAuthManager.getInstance(appContext).tokenProvider(appContext)
                    val semaphore = Semaphore(4)
                    val results = coroutineScope {
                        fileIds.map { fid ->
                            async {
                                semaphore.withPermit {
                                    val meta = api.getFileMetadata(fid, tokens)
                                    mapOf(
                                        "fileId" to fid,
                                        "ok" to (meta.status == "ok"),
                                        "status" to meta.status,
                                        "trashed" to meta.trashed,
                                        "size" to meta.size,
                                        "md5Checksum" to meta.md5Checksum,
                                        "httpCode" to meta.httpCode,
                                        "createdTime" to meta.createdTime,
                                        "modifiedTime" to meta.modifiedTime,
                                        "width" to meta.width,
                                        "height" to meta.height,
                                    )
                                }
                            }
                        }.awaitAll()
                    }
                    mainHandler.post { result.success(results) }
                }
            }
            "scanRevisions" -> {
                val appContext = context.applicationContext
                if (!com.james.easysave.AutoFree.isDevelopment(appContext)) {
                    result.notImplemented()
                    return true
                }
                scope.launch(Dispatchers.IO) {
                    try {
                        val found = DriveRevisionScan(
                            DriveApiClient(),
                            DriveAuthManager.getInstance(appContext).tokenProvider(appContext),
                        ).run()
                        mainHandler.post { result.success(found.toMap()) }
                    } catch (cancelled: kotlinx.coroutines.CancellationException) {
                        throw cancelled
                    } catch (e: Exception) {
                        val code = (e as? DriveApiException)?.code ?: "network"
                        DriveLog.w("[DRIVE] revision_scan failed code=$code")
                        mainHandler.post { result.error(code, null, null) }
                    }
                }
            }
            "mediaFrame" -> {
                val appContext = context.applicationContext
                val mediaId = call.argument<String>("mediaId").orEmpty()
                scope.launch(Dispatchers.IO) {
                    val frame = MediaFrame.read(appContext, mediaId)
                    mainHandler.post {
                        result.success(frame?.let { mapOf("width" to it.first, "height" to it.second) })
                    }
                }
            }
            "legacyCheckStatus" -> {
                val appContext = context.applicationContext
                scope.launch(Dispatchers.IO) {
                    val status = DriveLegacyCheck.status ?: try {
                        DriveLegacyCheck.waiting(
                            DriveUploadStore(appContext).use { it.getAllJobs() },
                        ) { MediaStoreBridge.resolvePresentMedia(appContext, it) != null }.size to "idle"
                    } catch (_: android.database.SQLException) {
                        0 to "idle"
                    }
                    mainHandler.post { result.success(mapOf("left" to status.first, "state" to status.second)) }
                }
            }
            "recordMismatches" -> {
                val files = call.argument<List<*>>("files").orEmpty().mapNotNull { DriveMismatch.of(it) }
                val cleared = call.argument<List<*>>("cleared").orEmpty().mapNotNull { it as? String }
                val appContext = context.applicationContext
                scope.launch(Dispatchers.IO) {
                    try {
                        DriveUploadStore(appContext).use { recordMismatches(it, files, cleared) }
                    } catch (cancelled: kotlinx.coroutines.CancellationException) {
                        throw cancelled
                    } catch (e: Exception) {
                        DriveLog.w("[FREE] blocked_file state=failed type=${e.javaClass.simpleName}")
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            // Source information was written into a file on the phone.
            "recordContentLink" -> {
                val appContext = context.applicationContext
                val link = ContentLink(
                    call.argument<String>("assetId").orEmpty(),
                    call.argument<String>("originalMd5").orEmpty(),
                    call.argument<Number>("originalSize")?.toLong() ?: 0L,
                    call.argument<String>("writtenMd5").orEmpty(),
                    call.argument<Number>("writtenSize")?.toLong() ?: 0L,
                )
                scope.launch(Dispatchers.IO) {
                    // Whether Drive has the original, so that its post data must name both.
                    val backedUp = try {
                        DriveUploadStore(appContext).use {
                            it.putContentLink(link) &&
                                it.contentLink(link.assetId)?.originalMd5.equals(it.getJob(link.assetId)?.md5, ignoreCase = true)
                        }
                    } catch (_: android.database.SQLException) {
                        false
                    }
                    DriveLog.d("[DRIVE] content_link asset=${DriveLog.shortHash(link.assetId)} source=backfill backed_up=$backedUp")
                    mainHandler.post { result.success(backedUp) }
                }
            }
            // A file that differs from its backup: only by the information of this app?
            "sameAsBackup" -> {
                val appContext = context.applicationContext
                val mediaId = call.argument<String>("mediaId")?.trim().orEmpty()
                val md5 = call.argument<String>("md5")
                val size = call.argument<Number>("size")?.toLong() ?: 0L
                scope.launch(Dispatchers.IO) {
                    val same = try {
                        resolveSource(appContext, mediaId)?.let { local ->
                            DriveUploadStore(appContext).use { sameAsBackup(local.source, local.size, md5, size, it) }
                        } ?: false
                    } catch (_: Exception) {
                        false
                    }
                    DriveLog.d("[DRIVE] same_as_backup media=${DriveLog.shortHash(mediaId)} same=$same")
                    mainHandler.post { result.success(same) }
                }
            }
            "computeMediaMd5" -> {
                val appContext = context.applicationContext
                val mediaId = ((call.arguments as? Map<*, *>)?.get("mediaId") as? String)?.trim().orEmpty()
                scope.launch(Dispatchers.IO) {
                    if (mediaId.isBlank()) {
                        mainHandler.post {
                            result.success(mapOf("ok" to false, "reason" to "missing_media_id"))
                        }
                        return@launch
                    }
                    val info = MediaStoreBridge.resolvePresentMedia(appContext, mediaId)
                    if (info == null) {
                        mainHandler.post {
                            result.success(mapOf("ok" to false, "reason" to "source_missing"))
                        }
                        return@launch
                    }
                    val outcome = try {
                        appContext.contentResolver.openInputStream(info.uri)?.use { stream ->
                            val digest = MessageDigest.getInstance("MD5")
                            val buf = ByteArray(64 * 1024)
                            var totalBytes = 0L
                            val marker = ProvenanceMarker()
                            while (true) {
                                val n = stream.read(buf)
                                if (n <= 0) break
                                digest.update(buf, 0, n)
                                marker.read(buf, n)
                                totalBytes += n
                            }
                            val hex = digest.digest().joinToString("") { "%02x".format(it) }
                            mapOf(
                                "ok" to true, "md5" to hex, "size" to totalBytes,
                                "sidecarRequired" to info.sidecarRequired,
                                "modifiedAt" to info.modifiedAt,
                                "hasProvenance" to marker.found(),
                            )
                        } ?: mapOf("ok" to false, "reason" to "open_failed")
                    } catch (_: Throwable) {
                        mapOf("ok" to false, "reason" to "read_failed")
                    }
                    mainHandler.post { result.success(outcome) }
                }
            }
            else -> return false
        }
        return true
    }

    private fun handleMethodCall(context: Context, call: MethodCall, result: MethodChannel.Result) {
        val scheduler = getOrCreateScheduler(context)
        if (handleReadOnlyCall(context, call, result)) return
        when (call.method) {
            // build 110: a cheap readiness probe so Dart only subscribes to the
            // Drive event channel when a native side actually exists (widget
            // tests have no plugin and would get a MissingPluginException).
            "ping" -> result.success(true)
            "loadCloudThumbnail" -> {
                val assetId = call.argument<String>("assetId").orEmpty()
                val driveFileId = call.argument<String>("driveFileId").orEmpty()
                val thumbnails = sharedThumbnails
                val freedThumbs = sharedFreedThumbs
                    ?: FreedThumbStore(
                        directory = java.io.File(context.applicationContext.filesDir, "freed_thumbs"),
                        cloudOnlyHashesProvider = {
                            FreedThumbStore.readCloudOnlyAssetHashes(context.applicationContext)
                        },
                    )
                if (assetId.isBlank()) {
                    result.success(null)
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val bytes = runCatching {
                        if (thumbnails != null && driveFileId.isNotBlank()) {
                            thumbnails.load(assetId, driveFileId)
                        } else {
                            freedThumbs.read(assetId)
                        }
                    }.getOrNull()
                    mainHandler.post { result.success(bytes) }
                }
            }
            "loadDriveOriginal" -> {
                val appContext = context.applicationContext
                val assetId = call.argument<String>("assetId")?.trim().orEmpty()
                val driveFileId = call.argument<String>("driveFileId")?.trim().orEmpty()
                val allowMobile = call.argument<Boolean>("allowMobile") ?: false
                if (driveFileId.isBlank()) {
                    result.success(mapOf("status" to "failed"))
                    return
                }
                val viewCache = sharedViewCache
                    ?: DriveViewCache(java.io.File(appContext.cacheDir, "drive_view")).also {
                        sharedViewCache = it
                    }
                scope.launch(Dispatchers.IO) {
                    var sizeHint: Long? = null
                    var md5Hint: String? = null
                    DriveUploadStore(appContext).use { store ->
                        val job = if (assetId.isNotBlank()) store.getJob(assetId) else null
                        val remote = store.getAllRemoteMediaCaches().firstOrNull {
                            (assetId.isNotBlank() && it.assetId == assetId) ||
                                it.driveFileId == driveFileId
                        }
                        sizeHint = remote?.size?.takeIf { it > 0L }
                            ?: job?.expectedSize?.takeIf { it > 0L }
                        md5Hint = remote?.md5?.takeIf { it.isNotBlank() }
                            ?: job?.takeIf { it.driveFileId == driveFileId }?.md5?.takeIf { it.isNotBlank() }
                    }
                    val prefs = appContext.getSharedPreferences(
                        "FlutterSharedPreferences",
                        Context.MODE_PRIVATE,
                    )
                    val checker = TransferService.sharedNetworkChecker
                        ?: AndroidNetworkCapabilityChecker(appContext).also {
                            TransferService.sharedNetworkChecker = it
                        }
                    val tokens = DriveAuthManager.getInstance(appContext).tokenProvider(appContext)
                    val res = try {
                        viewCache.loadOriginal(
                            assetId = assetId,
                            driveFileId = driveFileId,
                            tokenProvider = tokens,
                            allowMobile = allowMobile,
                            isWifiOnly = {
                                sharedScheduler?.wifiOnly
                                    ?: prefs.getBoolean("flutter.driveWifiOnly", true)
                            },
                            isUnmeteredNetwork = { checker.isDefaultNetworkUnmetered() },
                            expectedSizeHint = sizeHint,
                            expectedMd5Hint = md5Hint,
                        )
                    } catch (_: kotlinx.coroutines.CancellationException) {
                        DriveViewLoadResult(status = "cancelled")
                    }
                    mainHandler.post {
                        result.success(
                            mapOf(
                                "status" to res.status,
                                "source" to res.source,
                                "path" to res.path,
                                "bytes" to res.bytes,
                                "expectedBytes" to res.expectedBytes,
                            ),
                        )
                    }
                }
            }
            "cancelDriveOriginal" -> {
                val driveFileId = call.argument<String>("driveFileId")?.trim().orEmpty()
                if (driveFileId.isNotBlank()) {
                    sharedViewCache?.cancel(driveFileId)
                }
                result.success(null)
            }
            "generateFreedThumbs" -> {
                val appContext = context.applicationContext
                val freedThumbs = sharedFreedThumbs
                    ?: FreedThumbStore(
                        directory = java.io.File(appContext.filesDir, "freed_thumbs"),
                        cloudOnlyHashesProvider = { FreedThumbStore.readCloudOnlyAssetHashes(appContext) },
                    ).also {
                        sharedFreedThumbs = it
                    }
                val itemsRaw = (call.arguments as? Map<*, *>)?.get("items") as? List<*> ?: emptyList<Any?>()
                scope.launch(Dispatchers.IO) {
                    val started = System.currentTimeMillis()
                    var total = 0
                    var okCount = 0
                    var failedCount = 0
                    val itemResults = mutableListOf<Map<String, Any?>>()
                    for (item in itemsRaw) {
                        val map = item as? Map<*, *> ?: continue
                        val assetId = (map["assetId"] as? String)?.trim().orEmpty()
                        val mediaId = (map["mediaId"] as? String)?.trim().orEmpty()
                        val fallbackMime = (map["mimeType"] as? String)?.trim().orEmpty()
                        if (assetId.isBlank() || mediaId.isBlank()) {
                            if (assetId.isNotBlank() || mediaId.isNotBlank()) {
                                total++
                                failedCount++
                                val reason = if (assetId.isBlank()) "invalid_asset_id" else "missing_media_id"
                                itemResults.add(
                                    mapOf(
                                        "assetId" to assetId,
                                        "mediaId" to mediaId,
                                        "ok" to false,
                                        "reason" to reason,
                                    ),
                                )
                            }
                            continue
                        }
                        total++
                        val info = MediaStoreBridge.resolvePresentMedia(appContext, mediaId)
                        if (info == null) {
                            failedCount++
                            DriveLog.d("[FREE] thumb_gen_fail asset=${DriveLog.shortHash(assetId)} reason=source_missing")
                            itemResults.add(
                                mapOf(
                                    "assetId" to assetId,
                                    "mediaId" to mediaId,
                                    "ok" to false,
                                    "reason" to "source_missing",
                                ),
                            )
                            continue
                        }
                        val mime = info.mimeType.ifBlank { fallbackMime }
                        val outcome = freedThumbs.generateFromMediaWithReason(appContext, assetId, info.uri, mime)
                        if (outcome.ok) {
                            okCount++
                            itemResults.add(
                                mapOf(
                                    "assetId" to assetId,
                                    "mediaId" to mediaId,
                                    "ok" to true,
                                    "reason" to null,
                                ),
                            )
                        } else {
                            failedCount++
                            val reason = outcome.reason ?: "encode_failed"
                            DriveLog.d("[FREE] thumb_gen_fail asset=${DriveLog.shortHash(assetId)} reason=$reason")
                            itemResults.add(
                                mapOf(
                                    "assetId" to assetId,
                                    "mediaId" to mediaId,
                                    "ok" to false,
                                    "reason" to reason,
                                ),
                            )
                        }
                    }
                    val ms = System.currentTimeMillis() - started
                    DriveLog.d("[FREE] thumb_gen total=$total ok=$okCount failed=$failedCount ms=$ms")
                    mainHandler.post {
                        result.success(
                            mapOf(
                                "total" to total,
                                "ok" to okCount,
                                "failed" to failedCount,
                                "ms" to ms,
                                "results" to itemResults,
                            ),
                        )
                    }
                }
            }
            "enqueueUpload" -> {
                val filesRaw = (call.arguments as? Map<*, *>)?.get("files") as? List<*> ?: emptyList<Any?>()
                scope.launch(Dispatchers.IO) {
                    val jobs = mutableListOf<DriveUploadJob>()
                    for (item in filesRaw) {
                        val map = item as? Map<*, *> ?: continue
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
                            continue
                        }
                        if (mediaId.isBlank() || postId.isBlank()) continue

                        jobs.add(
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
                            ),
                        )

                        // Discover C2PA .xmp sidecar in Download/EasySave/ if present
                        if (role == "main") {
                            val sidecar = findSidecarMedia(context, mediaId)
                            if (sidecar != null) {
                                val (xmpMediaId, xmpName, xmpSize) = sidecar
                                val xmpAssetId = DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, "xmp")
                                jobs.add(
                                    DriveUploadJob(
                                        assetId = xmpAssetId,
                                        mediaId = xmpMediaId,
                                        platform = platform,
                                        postId = postId,
                                        itemIndex = itemIndex,
                                        role = "xmp",
                                        fileName = xmpName,
                                        mimeType = "application/rdf+xml",
                                        downloadedAt = downloadedAt,
                                        expectedSize = xmpSize,
                                    ),
                                )
                            }
                        }
                    }

                    val enqueued = if (jobs.isNotEmpty()) {
                        TransferService.startService(context)
                        scheduler.enqueue(jobs)
                    } else {
                        0
                    }
                    mainHandler.post { result.success(mapOf("enqueued" to enqueued)) }
                }
            }
            "cancel" -> {
                val assetId = call.argument<String>("assetId")
                if (!assetId.isNullOrBlank()) scheduler.cancel(assetId)
                TransferService.instance?.checkCombinedIdle()
                TransferService.instance?.updateNotificationNow()
                result.success(null)
            }
            "cancelAllQueued" -> {
                scheduler.cancelAllQueued()
                TransferService.instance?.checkCombinedIdle()
                TransferService.instance?.updateNotificationNow()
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
            "retryAllFailed" -> {
                TransferService.startService(context)
                scheduler.retryAllFailed()
                result.success(null)
            }
            "removeAllFailed" -> {
                scheduler.removeAllFailed()
                TransferService.instance?.checkCombinedIdle()
                TransferService.instance?.updateNotificationNow()
                result.success(null)
            }
            "clearCompleted" -> {
                // Hide synchronously so the very next snapshot() already excludes
                // the cleared jobs (immediate list refresh, no exit/re-enter).
                val cleared = scheduler.hideCompletedNow()
                TransferService.instance?.updateNotificationNow()
                result.success(mapOf("cleared" to cleared))
            }
            "clearAllJobs" -> {
                scheduler.clearAll()
                TransferService.instance?.checkCombinedIdle()
                TransferService.instance?.updateNotificationNow()
                result.success(null)
            }
            "setUploadPolicy" -> {
                val wifiOnly = call.argument<Boolean>("wifiOnly") ?: true
                scheduler.setWifiOnly(wifiOnly)
                result.success(null)
            }
            "pauseQueue" -> {
                val reason = call.argument<String>("reason") ?: "disconnected"
                scheduler.pauseQueue(reason)
                result.success(null)
            }
            "resumeQueue" -> {
                TransferService.startService(context)
                scheduler.resumeQueue()
                result.success(null)
            }
            "deleteDriveBackups" -> {
                val assetIds = call.argument<List<*>>("assetIds")?.mapNotNull { it as? String } ?: emptyList()
                val tasks = assetIds.distinct().filterNot { it.startsWith("delete:") }.mapNotNull { target ->
                    val key = target.removePrefix("post:")
                    val platform = key.substringBefore(':')
                    val postId = key.substringAfter(':', "").substringBeforeLast('#')
                    if (postId.isBlank()) return@mapNotNull null
                    DriveUploadJob(
                        assetId = "delete:$target",
                        mediaId = target,
                        platform = platform,
                        postId = postId,
                        itemIndex = 0,
                        role = "delete",
                        fileName = "移到 Drive 回收站",
                        mimeType = "",
                        downloadedAt = System.currentTimeMillis(),
                        expectedSize = 0L,
                        kind = DriveUploadJob.KIND_DELETE,
                    )
                }
                if (tasks.isNotEmpty()) TransferService.startService(context)
                scope.launch(Dispatchers.IO) {
                    try {
                        scheduler.enqueue(tasks)
                        scheduler.awaitActorIdle()
                        val persisted = DriveUploadStore(context).use { store ->
                            tasks.count { store.getJob(it.assetId) != null }
                        }
                        DriveLog.d("[DRIVE] cloud_delete queued=$persisted")
                        mainHandler.post {
                            result.success(mapOf("queued" to persisted, "failed" to (assetIds.distinct().size - persisted)))
                        }
                    } catch (cancelled: kotlinx.coroutines.CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        DriveLog.w("[DRIVE] cloud_delete state=enqueue_failed")
                        mainHandler.post { result.error("cloud_delete_enqueue_failed", null, null) }
                    }
                }
            }
            "cancelPendingDeletes" -> {
                val platform = call.argument<String>("platform").orEmpty()
                val postId = call.argument<String>("postId").orEmpty()
                if (platform.isNotBlank() && postId.isNotBlank()) scheduler.cancelDeletes(platform, postId)
                result.success(null)
            }
            "markLocalDeleted" -> {
                // build 111 fix 4: "keep the Drive copy" branch of single-item
                // delete. DB-only marker (no Drive call, no JSON rebuild here —
                // the Dart caller rebuilds the post JSON right after, same as
                // deleteDriveBackups). The in-memory scheduler copy must be
                // synced too: it is the source of later full-row persists.
                val assetIds = call.argument<List<*>>("assetIds")?.mapNotNull { it as? String } ?: emptyList()
                if (assetIds.isEmpty()) {
                    result.success(mapOf("marked" to 0))
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val now = System.currentTimeMillis()
                    val marked = DriveUploadStore(context).markLocalDeleted(assetIds, now)
                    for (assetId in assetIds.distinct()) {
                        scheduler.jobs[assetId]?.let { cur ->
                            scheduler.jobs[assetId] = cur.copy(localDeletedAt = now)
                        }
                    }
                    val hidden = scheduler.setDeletedMissing(assetIds, true)
                    if (hidden > 0) DriveLog.missingHidden(hidden)
                    mainHandler.post {
                        result.success(mapOf("marked" to marked))
                    }
                }
            }
            "markPostsLocalDeleted" -> {
                val postsRaw = (call.arguments as? Map<*, *>)?.get("posts") as? List<*> ?: emptyList<Any?>()
                val posts = postsRaw.mapNotNull { item ->
                    val map = item as? Map<*, *> ?: return@mapNotNull null
                    val platform = (map["platform"] as? String)?.trim().orEmpty()
                    val postId = (map["postId"] as? String)?.trim().orEmpty()
                    if (platform.isBlank() || postId.isBlank()) null else platform to postId
                }
                if (posts.isEmpty()) {
                    result.success(mapOf("marked" to 0, "enqueued" to 0))
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val (marked, enqueued) = markPostsLocalDeleted(
                        context = context,
                        posts = posts,
                        schedulerOverride = scheduler,
                    )
                    mainHandler.post {
                        result.success(mapOf("marked" to marked, "enqueued" to enqueued))
                    }
                }
            }
            "clearPostsLocalDeleted" -> {
                val postsRaw = (call.arguments as? Map<*, *>)?.get("posts") as? List<*> ?: emptyList<Any?>()
                val posts = postsRaw.mapNotNull { item ->
                    val map = item as? Map<*, *> ?: return@mapNotNull null
                    val platform = (map["platform"] as? String)?.trim().orEmpty()
                    val postId = (map["postId"] as? String)?.trim().orEmpty()
                    if (platform.isBlank() || postId.isBlank()) null else platform to postId
                }
                if (posts.isEmpty()) {
                    result.success(mapOf("cleared" to 0, "enqueued" to 0))
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val (cleared, enqueued) = clearPostsLocalDeleted(
                        context = context,
                        posts = posts,
                        schedulerOverride = scheduler,
                    )
                    mainHandler.post {
                        result.success(mapOf("cleared" to cleared, "enqueued" to enqueued))
                    }
                }
            }
            "reconcile" -> {
                val force = call.argument<Boolean>("force") ?: false
                scope.launch(Dispatchers.IO) {
                    // build 137: the reconciler only catches DriveApiException,
                    // so an OkHttp DNS / connect failure (IOException) used to
                    // escape this coroutine and kill the process when the app
                    // started in airplane mode. Report it as waiting_network
                    // instead; the throttle timestamp is left untouched so the
                    // next foreground / network change retries.
                    try {
                        val res = runReconcile(context.applicationContext, force = force)
                        mainHandler.post {
                            result.success(mapOf(
                                "mode" to res.mode,
                                "checked" to res.checked,
                                "missing" to res.missing,
                                "requeued" to res.requeued,
                                "driveListed" to res.driveListed,
                                "adopted" to res.adopted,
                                "orphan" to res.orphan,
                            ))
                        }
                    } catch (cancelled: kotlinx.coroutines.CancellationException) {
                        throw cancelled
                    } catch (_: java.io.IOException) {
                        DriveLog.d("[DRIVE] reconcile state=waiting_network")
                        mainHandler.post { result.error("waiting_network", "等待网络", null) }
                    } catch (e: Exception) {
                        DriveLog.w("[DRIVE] reconcile state=failed")
                        mainHandler.post { result.error("reconcile_failed", e.message, null) }
                    }
                }
            }
            "rebackupMissing" -> {
                val platform = call.argument<String>("platform")?.trim()?.lowercase()
                val postId = call.argument<String>("postId")?.trim()?.takeIf { it.isNotEmpty() }
                if (platform.isNullOrBlank()) {
                    result.error("bad_args", "platform required", null)
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val appContext2 = context.applicationContext
                    val sched = getOrCreateScheduler(appContext2)
                    val targets = sched.countCloudMissing(platform, postId)
                    if (targets == 0) {
                        mainHandler.post { result.success(mapOf("enqueued" to 0, "targets" to 0)) }
                        return@launch
                    }
                    TransferService.startService(appContext2)
                    val enqueued = sched.rebackupMissing(platform, postId)
                    mainHandler.post {
                        result.success(mapOf("enqueued" to enqueued, "targets" to targets))
                    }
                }
            }
            "handleCloudMissing" -> {
                val assetIds = ((call.arguments as? Map<*, *>)?.get("assetIds") as? List<*>)
                    ?.mapNotNull { (it as? String)?.trim()?.takeIf { s -> s.isNotEmpty() } }
                    ?.distinct()
                    ?: emptyList()
                if (assetIds.isEmpty()) {
                    result.success(emptyMap<String, String>())
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val appContext2 = context.applicationContext
                    val sched = getOrCreateScheduler(appContext2)
                    val prefs = appContext2.getSharedPreferences(
                        "FlutterSharedPreferences",
                        Context.MODE_PRIVATE,
                    )
                    val historyCatalog = DriveHistoryCatalog(
                        sourceFactory = { SqliteHistoryCatalogSource(appContext2) },
                    )
                    // Ensure scheduler's in-memory jobs map is loaded before mutating.
                    val jobsById = sched.snapshot().associateBy { it.assetId }
                    val missingJobs = DriveUploadStore(appContext2).use { store ->
                        assetIds.mapNotNull { aid ->
                            (jobsById[aid] ?: store.getJob(aid))
                                ?.takeIf { it.kind == DriveUploadJob.KIND_MEDIA }
                        }
                    }
                    if (missingJobs.isEmpty()) {
                        mainHandler.post { result.success(emptyMap<String, String>()) }
                        return@launch
                    }
                    val auto = prefs.getBoolean("flutter.driveAutoBackup", false)
                    val actions = DriveChangesReconciler.handleMissingJobs(
                        missing = missingJobs,
                        scheduler = sched,
                        mediaResolver = { mediaId ->
                            val info = MediaStoreBridge.resolvePresentMedia(appContext2, mediaId)
                                ?: return@handleMissingJobs null
                            ResolvedDriveSource(
                                source = ContentUriUploadSource(
                                    appContext2.contentResolver,
                                    info.uri,
                                    info.size,
                                ),
                                size = info.size,
                                mimeType = info.mimeType,
                                fileName = info.displayName,
                            )
                        },
                        autoBackup = { auto },
                        isLocalDeleted = { job ->
                            job.localDeletedAt != null ||
                                historyCatalog.isLocallyDeleted(
                                    job.platform,
                                    job.postId,
                                    job.itemIndex,
                                    job.role,
                                )
                        },
                    )
                    if (actions.values.any { it == "requeued" }) {
                        TransferService.startService(appContext2)
                    }
                    if (actions.isNotEmpty()) {
                        broadcastEvent(
                            DriveUploadProgressEvent(
                                type = "snapshot_changed",
                                assetId = "",
                                state = DriveJobState.DONE,
                                uploadedBytes = 0L,
                                totalBytes = 0L,
                            ),
                        )
                    }
                    mainHandler.post { result.success(actions) }
                }
            }
            "notifyPostTagsChanged", "reconcilePostTags", "postTagSyncStatus" -> {
                val keys = if (call.method == "notifyPostTagsChanged") {
                    (call.arguments as? List<*>)?.filterIsInstance<String>()?.toSet().orEmpty()
                } else null
                scope.launch(Dispatchers.IO) {
                    try {
                        val status = scanTags(context, scheduler, keys, call.method != "postTagSyncStatus")
                        mainHandler.post { result.success(status) }
                    } catch (_: Exception) {
                        mainHandler.post { result.error("tag_status", "Tag catalog unavailable", null) }
                    }
                }
            }
            "enqueuePostJson", "enqueuePost" -> {
                // Single native path for every posts JSON write: the scheduler
                // builds the body from drive_upload.db + transfer.db, so the UI
                // only ever asks for a post to be rewritten.
                val platform = call.argument<String>("platform")?.trim()?.lowercase()
                val postId = call.argument<String>("postId")?.trim()
                val reason = call.argument<String>("reason")?.trim()?.ifBlank { null } ?: "content_changed"
                if (platform.isNullOrBlank() || postId.isNullOrBlank()) {
                    result.error("bad_args", "platform/postId required", null)
                    return
                }
                scope.launch(Dispatchers.IO) {
                    val queued = scheduler.enqueuePostJson(platform, postId, reason)
                    if (queued) TransferService.startService(context.applicationContext)
                    mainHandler.post {
                        result.success(mapOf("queued" to queued))
                    }
                }
            }
            "snapshot" -> {
                scope.launch(Dispatchers.IO) {
                    val list = scheduler.snapshot().map { jobToMap(it, context) }
                    mainHandler.post { result.success(list) }
                }
            }
            "getQueueStatus" -> {
                scope.launch(Dispatchers.IO) {
                    try {
                        val list = scheduler.snapshot().map { jobToMap(it, context) }
                        val remoteMedia = DriveUploadStore(context.applicationContext).use { store ->
                            store.getAllRemoteMediaCaches()
                                .filter { it.assetId.isNotBlank() }
                                .associate { it.assetId to it.driveFileId }
                        }
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "pausedReason" to scheduler.queuePausedReason,
                                    "wifiOnly" to scheduler.wifiOnly,
                                    "jobs" to list,
                                    "remoteMedia" to remoteMedia,
                                ),
                            )
                        }
                    } catch (e: Exception) {
                        mainHandler.post { result.error("queue_status_failed", e.message, null) }
                    }
                }
            }
            "syncRestoreCatalog", "fetchRestoreDryRunSnapshot" -> {
                val appContext = context.applicationContext
                val auth = DriveAuthManager.getInstance(appContext)
                if (!auth.isSignedIn()) {
                    result.error("not_signed_in", "未连接 Google 账号", null)
                    return
                }
                if (!auth.hasDriveScopeCached()) {
                    result.error("missing_scope", "未授权 Google Drive 权限", null)
                    return
                }
                if (auth.needsReauth()) {
                    result.error("needs_auth", "需要重新授权 Google Drive", null)
                    return
                }
                val forceFull = call.argument<Boolean>("forceFull") ?: false
                scope.launch(Dispatchers.IO) {
                    try {
                        val store = DriveUploadStore(appContext)
                        val prefs = SharedPreferencesReconcilePrefs(
                            appContext.getSharedPreferences(
                                "FlutterSharedPreferences",
                                Context.MODE_PRIVATE,
                            ),
                        )
                        val syncer = DriveCatalogSyncer(
                            api = DriveApiClient(),
                            tokenProvider = auth.tokenProvider(appContext),
                            cacheStore = store,
                            prefs = prefs,
                        )
                        val syncRes = syncer.sync(forceFull = forceFull) { progress ->
                            broadcastCatalogProgress(
                                stage = progress.stage,
                                completed = progress.completed,
                                total = progress.total,
                            )
                        }
                        val postJsons = syncRes.posts.map { cp ->
                            mapOf(
                                "driveFileId" to cp.driveFileId,
                                "postKey" to cp.postKey,
                                "modifiedTime" to cp.modifiedTime,
                                "md5Checksum" to cp.md5Checksum,
                                "fetchedAt" to cp.fetchedAt,
                                "json" to cp.jsonContent,
                            )
                        }
                        val mediaList = syncRes.media.map { mf ->
                            mapOf(
                                "assetId" to mf.assetId,
                                "fileId" to mf.driveFileId,
                                "size" to mf.size,
                                "md5Checksum" to mf.md5,
                                "modifiedTime" to mf.modifiedTime,
                                "platform" to mf.platform,
                                "postId" to mf.postId,
                                "itemIndex" to mf.itemIndex,
                                "role" to mf.role,
                            )
                        }
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "mode" to syncRes.mode,
                                    "fetched" to syncRes.fetched,
                                    "cached" to syncRes.cached,
                                    "postJsons" to postJsons,
                                    "mediaFiles" to mediaList,
                                    "elapsedMs" to syncRes.elapsedMs,
                                ),
                            )
                        }
                    } catch (e: DriveApiException) {
                        mainHandler.post {
                            result.error(e.code, e.message, null)
                        }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("dryrun_failed", t.message ?: t.javaClass.simpleName, null)
                        }
                    }
                }
            }
            "registerRestoredDriveFiles" -> {
                val appContext = context.applicationContext
                val rawFiles = call.argument<List<Map<String, Any?>>>("files") ?: emptyList()
                scope.launch(Dispatchers.IO) {
                    val store = DriveUploadStore(appContext)
                    val sched = getSchedulerOrNull()
                    var registered = 0
                    val now = System.currentTimeMillis()
                    for (m in rawFiles) {
                        val assetId = (m["assetId"] as? String)?.trim().orEmpty()
                        val driveFileId = (m["driveFileId"] as? String)?.trim().orEmpty()
                        val platform = (m["platform"] as? String)?.trim()?.lowercase().orEmpty()
                        val postId = (m["postId"] as? String)?.trim().orEmpty()
                        if (assetId.isEmpty() || driveFileId.isEmpty() || platform.isEmpty() || postId.isEmpty()) {
                            continue
                        }
                        val expectedSize = (m["expectedSize"] as? Number)?.toLong() ?: 0L
                        val job = DriveUploadJob(
                            assetId = assetId,
                            mediaId = (m["mediaId"] as? String)?.trim().orEmpty(),
                            platform = platform,
                            postId = postId,
                            itemIndex = (m["itemIndex"] as? Number)?.toInt() ?: 1,
                            role = (m["role"] as? String)?.trim()?.ifEmpty { "main" } ?: "main",
                            fileName = (m["fileName"] as? String)?.trim().orEmpty(),
                            mimeType = (m["mimeType"] as? String)?.trim()?.ifEmpty { "application/octet-stream" }
                                ?: "application/octet-stream",
                            downloadedAt = (m["downloadedAt"] as? Number)?.toLong() ?: now,
                            expectedSize = expectedSize,
                            uploadedBytes = expectedSize,
                            state = DriveJobState.DONE,
                            driveFileId = driveFileId,
                            queueHidden = true,
                            kind = DriveUploadJob.KIND_MEDIA,
                            md5 = (m["md5"] as? String)?.trim()?.takeIf { it.isNotEmpty() },
                            updatedAt = now,
                        ).let { restored ->
                            val local = MediaStoreBridge.resolvePresentMedia(appContext, restored.mediaId)
                            if (local == null) restored else restored.comparedBySize(local.size)
                        }
                        val existing = store.getJob(assetId)
                        if (existing == null) {
                            if (sched != null) {
                                if (sched.registerAdopted(job)) registered++
                            } else {
                                store.upsertJob(job)
                                registered++
                            }
                        } else if (existing.reason in DriveUploadJob.DIFFERS &&
                            (job.mediaId.isEmpty() || job.mediaId == existing.mediaId)
                        ) {
                            // Still the local file that differs from Drive.
                            continue
                        } else if (existing.unchecked &&
                            (job.mediaId.isEmpty() || job.mediaId == existing.mediaId)
                        ) {
                            continue
                        } else if (existing.state != DriveJobState.DONE || existing.driveFileId.isNullOrBlank()) {
                            val updated = existing.copy(
                                state = job.state,
                                reason = job.reason,
                                queueHidden = job.queueHidden,
                                driveFileId = driveFileId,
                                md5 = job.md5 ?: existing.md5,
                                expectedSize = if (expectedSize > 0) expectedSize else existing.expectedSize,
                                uploadedBytes = if (expectedSize > 0) expectedSize else existing.uploadedBytes,
                                mediaId = job.mediaId.ifEmpty { existing.mediaId },
                                updatedAt = now,
                            )
                            store.upsertJob(updated)
                            sched?.jobs?.computeIfPresent(assetId) { _, _ -> updated }
                            registered++
                        }
                    }
                    DriveLog.d("[DRIVE] restore_register count=$registered total=${rawFiles.size}")
                    checkAdopted(appContext, getOrCreateScheduler(appContext))
                    mainHandler.post { result.success(registered) }
                }
            }
            else -> result.notImplemented()
        }
    }

    /** Off the main thread: a missing backup in the queue is looked up in the album. */
    private fun jobToMap(job: DriveUploadJob, context: Context): Map<String, Any?> = mapOf(
        "localMissing" to (
            job.state == DriveJobState.CLOUD_MISSING && !job.queueHidden &&
                job.kind == DriveUploadJob.KIND_MEDIA &&
                MediaStoreBridge.resolvePresentMedia(context, job.mediaId) == null
            ),
        "assetId" to job.assetId,
        "mediaId" to job.mediaId,
        "platform" to job.platform,
        "postId" to job.postId,
        "itemIndex" to job.itemIndex,
        "role" to job.role,
        "fileName" to job.fileName,
        "mimeType" to job.mimeType,
        "downloadedAt" to job.downloadedAt,
        "updatedAt" to job.updatedAt,
        "addedAt" to job.addedAt,
        "completedAt" to job.completedAt,
        "uploadSuccessAt" to job.uploadSuccessAt,
        "uploadSuccessAccount" to job.uploadSuccessAccount,
        "uploadSuccessFileId" to job.uploadSuccessFileId,
        "uploadSuccessMd5" to job.uploadSuccessMd5,
        "uploadSuccessSize" to job.uploadSuccessSize,
        "expectedSize" to job.expectedSize,
        "uploadedBytes" to job.uploadedBytes,
        "state" to job.state.value,
        "reason" to job.reason,
        "driveFileId" to job.driveFileId,
        "queueHidden" to job.queueHidden,
        "kind" to job.kind,
        "md5" to job.md5,
        "needsCheck" to job.needsCheck,
    )

    private fun broadcastCatalogProgress(stage: String, completed: Int, total: Int) {
        val payload = mapOf(
            "type" to "catalog_sync_progress",
            "assetId" to "",
            "state" to DriveJobState.DONE.value,
            "uploadedBytes" to completed.toLong(),
            "totalBytes" to total.toLong(),
            "reason" to stage,
            "driveFileId" to null,
            "pausedReason" to null,
            "nativeMs" to System.currentTimeMillis(),
            "kind" to "catalog",
            "stage" to stage,
            "completed" to completed,
            "total" to total,
        )
        broadcastPayload(payload, eventLabel = "catalog_sync_progress")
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
            "pausedReason" to event.pausedReason,
            "nativeMs" to event.nativeMs,
            "kind" to event.kind,
        )
        broadcastPayload(payload, eventLabel = event.type)
    }

    private fun broadcastPayload(payload: Map<String, Any?>, eventLabel: String) {
        mainHandler.post {
            // build 113: a sink that throws is a dead engine connection. Remove
            // it from the process-level registry so a later Dart re-subscribe
            // (onListen) installs a fresh sink instead of broadcasting into a
            // list that only ever grows. eventSinks is a CopyOnWriteArrayList,
            // so removal during iteration is safe.
            for (sink in eventSinks) {
                try {
                    sink.success(payload)
                } catch (t: Throwable) {
                    eventSinks.remove(sink)
                    DriveLog.w("[DRIVE] event_bridge state=sink_dropped event=$eventLabel error=${t.javaClass.simpleName} remaining=${eventSinks.size}")
                }
            }
        }
    }
}
