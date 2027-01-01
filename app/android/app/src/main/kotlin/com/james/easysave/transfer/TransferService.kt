package com.james.easysave.transfer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.james.easysave.MainActivity
import com.james.easysave.R
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import java.util.concurrent.CopyOnWriteArraySet

/**
 * 传输前台服务（TransferService）。
 *
 * 属性与规范：
 * - foregroundServiceType=dataSync；
 * - Manifest 声明 FOREGROUND_SERVICE 与 FOREGROUND_SERVICE_DATA_SYNC；
 * - 单一固定通知 ID（9200）；
 * - 没有活动任务 60 秒后自行停止；
 * - 实现 onTimeout(int, int)（Android 15 起 24 小时内限 6 小时）：停止所有写入，任务转 interrupted，原因 fgs_timeout，然后 stopSelf()；
 * - 不从 BOOT_COMPLETED 启动。
 */
class TransferService : Service() {

    companion object {
        const val NOTIFICATION_CHANNEL_ID = "easysave_transfer"
        const val NOTIFICATION_ID = 9200
        const val SUMMARY_NOTIFICATION_ID = 9201
        const val IDLE_STOP_DELAY_MS = 60_000L
        /// 下一轮汇总（"传输完成 …"）延迟发出的时间，避免下载结束到上传开始
        /// 之间闪一下上一轮的汇总。
        const val SUMMARY_DELAY_MS = 3_000L

        const val ACTION_START = "com.james.easysave.transfer.action.START"
        const val ACTION_STOP = "com.james.easysave.transfer.action.STOP"

        @Volatile
        var instance: TransferService? = null

        @Volatile
        private var sharedScheduler: TransferScheduler? = null

        @Volatile
        var sharedNetworkChecker: AndroidNetworkCapabilityChecker? = null

        private val nativeListeners = CopyOnWriteArraySet<(TransferEvent) -> Unit>()

        fun addTransferListener(listener: (TransferEvent) -> Unit) {
            nativeListeners.add(listener)
        }

        fun removeTransferListener(listener: (TransferEvent) -> Unit) {
            nativeListeners.remove(listener)
        }

        fun getSnapshotJobs(context: Context): List<TransferJob> {
            sharedScheduler?.let { return it.jobsSnapshot }
            return try {
                TransferStore(context.applicationContext).use { it.getAllJobs() }
            } catch (_: Throwable) {
                emptyList()
            }
        }

        /** Without creating anything: false before the first download of this process. */
        fun isDownloading(): Boolean = (sharedScheduler?.notificationSnapshot?.activeCount ?: 0) > 0

        @Synchronized
        fun getOrCreateScheduler(context: Context): TransferScheduler {
            sharedScheduler?.let { return it }
            val appContext = context.applicationContext
            val store = TransferStore(appContext)
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
            val networkChecker = AndroidNetworkCapabilityChecker(appContext).also {
                sharedNetworkChecker = it
            }
            val scheduler = TransferScheduler(
                store = store,
                workerFactory = { job ->
                    if (job.fakePlan != null) {
                        FakeWorker()
                    } else {
                        HttpWorker(context = appContext)
                    }
                },
                scope = scope,
                networkChecker = networkChecker,
                eventListener = { event ->
                    TransferChannels.broadcastEvent(event)
                    instance?.onTransferEvent(event)
                    nativeListeners.forEach { listener ->
                        try {
                            listener(event)
                        } catch (_: Throwable) {
                        }
                    }
                },
                onIdleChanged = { isIdle ->
                    instance?.onIdleChanged(isIdle)
                },
                transfersDir = java.io.File(appContext.filesDir, "transfers"),
                publisher = MediaStorePublisher(appContext),
                restoreWifiOnly = {
                    appContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                        .getBoolean("flutter.driveWifiOnly", true)
                },
                onSourceAdded = {
                    com.james.easysave.drive.DriveUploadChannels.recordSourceAdded(appContext, it)
                },
            )
            // 启动时恢复
            scheduler.handleRestoreFromStore()
            sharedScheduler = scheduler
            return scheduler
        }

        fun startService(context: Context) {
            val intent = Intent(context, TransferService::class.java).apply {
                action = ACTION_START
            }
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (t: Throwable) {
                TransferLog.e("Failed to start TransferService: ${t.message}", t)
            }
        }
    }

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var idleRunnable: Runnable? = null
    private var isForegroundStarted = false
    private var lastNotifyMs = 0L

    /// Debounces the "传输完成" summary so a new round (auto-enqueue / new task)
    /// cancels it instead of flashing the previous round's summary first.
    private val summaryDebouncer = SummaryDebouncer(SUMMARY_DELAY_MS) { System.currentTimeMillis() }
    private var summaryRecheckRunnable: Runnable? = null

    lateinit var scheduler: TransferScheduler
    private var networkMonitor: TransferNetworkMonitor? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        startForegroundNotification()
        instance = this
        // build 113: event-sink registries (TransferChannels / DriveUploadChannels /
        // DrivePrototypeBridge) and sharedScheduler are process-level singletons,
        // NOT owned by this service. A restart here re-attaches the scheduler's
        // eventListener to those registries, so already-connected engines keep
        // receiving events across stopSelf() -> restart cycles. onDestroy must
        // never clear them.
        scheduler = getOrCreateScheduler(this)
        com.james.easysave.drive.DriveUploadChannels.startDriveMaintenance(this, serviceScope)
        com.james.easysave.drive.DriveUploadChannels.maybeRunStartupReconcile(this)

        val checker = sharedNetworkChecker ?: AndroidNetworkCapabilityChecker(applicationContext).also {
            sharedNetworkChecker = it
        }
        networkMonitor = TransferNetworkMonitor(this, scheduler, checker).apply {
            start()
        }

        checkCombinedIdle()
        TransferLog.i("TransferService created")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundNotification()
        val action = intent?.action
        if (action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        com.james.easysave.drive.DrivePrototypeBridge.handleServiceIntent(this, intent, serviceScope)
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                "EasySave 传输服务",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "EasySave 后台媒体下载与云端传输服务"
                setShowBadge(false)
            }
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(channel)
        }
    }

    private fun buildNotification(
        contentTitle: String = "EasySave 传输服务",
        contentText: String = "后台传输服务运行中",
        progressPct: Int? = null,
        openRoute: String? = null,
        ongoing: Boolean = true,
    ): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (openRoute != null) {
                putExtra("open_route", openRoute)
            }
        }
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val pendingIntent = PendingIntent.getActivity(this, if (openRoute != null) 1 else 0, launchIntent, flags)

        val builder = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(contentTitle)
            .setContentText(contentText)
            .setStyle(NotificationCompat.BigTextStyle().bigText(contentText))
            .setOngoing(ongoing)
            .setAutoCancel(!ongoing)
            .setOnlyAlertOnce(true)
            .setContentIntent(pendingIntent)
            .setPriority(NotificationCompat.PRIORITY_LOW)
        if (progressPct != null) {
            builder.setProgress(100, progressPct.coerceIn(0, 100), false)
        }
        return builder.build()
    }

    fun onTransferEvent(event: TransferEvent) {
        val now = System.currentTimeMillis()
        if (event is TransferEvent.Progress && now - lastNotifyMs < 800L) return
        lastNotifyMs = now
        mainHandler.post {
            updateCombinedNotification()
        }
    }

    fun onDriveEvent(event: com.james.easysave.drive.DriveUploadProgressEvent) {
        val now = System.currentTimeMillis()
        if (event.type == "job_progress" && now - lastNotifyMs < 800L) return
        lastNotifyMs = now
        mainHandler.post {
            updateCombinedNotification()
        }
    }

    fun updateNotificationNow() {
        mainHandler.post {
            updateCombinedNotification()
        }
    }

    private fun updateCombinedNotification() {
        val dlSnap = scheduler.notificationSnapshot
        val driveScheduler = com.james.easysave.drive.DriveUploadChannels.getSchedulerOrNull()
        val ulSummary = driveScheduler?.notificationSnapshot
            ?: com.james.easysave.drive.DriveNotificationSummary(0, 0, 0)
        val dlActive = dlSnap.activeCount > 0
        val ulActive = ulSummary.activeCount > 0
        val hasWork = dlSnap.totalCount > 0 || ulSummary.totalCount > 0

        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        if (dlActive || ulActive) {
            // A round is running (or a new task was just enqueued): drop any
            // not-yet-shown summary and show live progress instead, so the
            // previous round's summary never flashes between rounds.
            summaryDebouncer.onActivity()
            cancelSummaryRecheck()
            nm.cancel(SUMMARY_NOTIFICATION_ID)
            showProgressNotification(nm, dlSnap, ulSummary)
            return
        }

        if (!hasWork) {
            summaryDebouncer.onIdle(hasWork = false)
            cancelSummaryRecheck()
            return
        }

        // Both directions idle but there is finished work to report. Delay the
        // summary roughly SUMMARY_DELAY_MS so a new round starting within that
        // window replaces it with progress instead of flashing the summary first.
        summaryDebouncer.onIdle(hasWork = true)
        val fireAtMs = summaryDebouncer.fireTimeMs ?: return
        val now = System.currentTimeMillis()
        if (now >= fireAtMs) {
            summaryDebouncer.fireAt(now)
            showSummaryIfStillIdle(nm)
            return
        }
        if (summaryRecheckRunnable == null) {
            val runnable = Runnable {
                summaryRecheckRunnable = null
                updateCombinedNotification()
            }
            summaryRecheckRunnable = runnable
            mainHandler.postDelayed(runnable, (fireAtMs - now).coerceAtLeast(1L))
        }
    }

    private fun cancelSummaryRecheck() {
        summaryRecheckRunnable?.let { mainHandler.removeCallbacks(it) }
        summaryRecheckRunnable = null
    }

    private fun showSummaryIfStillIdle(nm: NotificationManager) {
        val dlSnap = scheduler.notificationSnapshot
        val driveScheduler = com.james.easysave.drive.DriveUploadChannels.getSchedulerOrNull()
        val ulSummary = driveScheduler?.notificationSnapshot
            ?: com.james.easysave.drive.DriveNotificationSummary(0, 0, 0)
        if (dlSnap.activeCount > 0 || ulSummary.activeCount > 0) {
            // A new round slipped in while we were waiting: cancel the summary
            // and show live progress instead.
            nm.cancel(SUMMARY_NOTIFICATION_ID)
            summaryDebouncer.onActivity()
            showProgressNotification(nm, dlSnap, ulSummary)
            return
        }
        if (dlSnap.totalCount == 0 && ulSummary.totalCount == 0) return
        showSummaryNotification(nm, dlSnap, ulSummary)
    }

    private fun showProgressNotification(
        nm: NotificationManager,
        dlSnap: TransferNotificationSnapshot,
        ulSummary: com.james.easysave.drive.DriveNotificationSummary,
    ) {
        val dlTotalCount = dlSnap.totalCount
        val dlDoneCount = dlSnap.doneCount
        val dlPct = if (dlSnap.totalBytes > 0) {
            ((dlSnap.readBytes * 100) / dlSnap.totalBytes).toInt().coerceIn(0, 100)
        } else {
            null
        }

        val ulTotalCount = ulSummary.totalCount
        val ulDoneCount = ulSummary.doneCount
        val ulFailedCount = ulSummary.failedCount
        val ulPct = if (ulSummary.totalBytes > 0) {
            ((ulSummary.uploadedBytes * 100) / ulSummary.totalBytes).toInt().coerceIn(0, 100)
        } else {
            null
        }
        val pausedReason = ulSummary.pausedReason

        val title: String
        val text: String
        val pct: Int?
        val openRoute: String?
        if (dlSnap.activeCount == 0 && pausedReason == "needs_reauth") {
            title = "Google Drive 需要重新授权"
            text = "云备份已暂停，请打开应用重新授权"
            pct = null
            openRoute = "upload_queue"
        } else if (dlSnap.activeCount == 0 && pausedReason == "storage_quota_exceeded") {
            title = "Google Drive 空间不足"
            text = "云备份已暂停，请清理空间后重试"
            pct = null
            openRoute = "upload_queue"
        } else {
            val networkValidated = sharedNetworkChecker?.isDefaultNetworkValidated() ?: true
            val dlAnyWorking = dlSnap.runningCount > 0 || dlSnap.finishingCount > 0
            val dlWaiting = dlSnap.activeCount > 0 && !networkValidated && !dlAnyWorking
            val ulAnyWorking = ulSummary.runningCount > 0
            val ulWaitingNetwork = ulSummary.activeCount > 0 && !networkValidated && !ulAnyWorking
            val ulWaitingWifi = ulSummary.activeCount > 0 &&
                networkValidated && ulSummary.wifiOnly && !ulSummary.unmetered && !ulAnyWorking

            val activeParts = mutableListOf<String>()
            if (dlSnap.activeCount > 0) {
                val operation = if (dlSnap.restoringCount > 0) "从云端恢复" else "下载"
                activeParts.add(
                    when {
                        dlSnap.restoreWaitingWifi -> "等待 Wi-Fi · $operation $dlDoneCount/$dlTotalCount"
                        dlWaiting -> "等待网络 · $operation $dlDoneCount/$dlTotalCount（联网后自动继续）"
                        else -> "正在$operation $dlDoneCount/$dlTotalCount"
                    },
                )
            }
            if (ulSummary.activeCount > 0) {
                activeParts.add(when {
                    ulWaitingNetwork ->
                        "等待网络 · 备份 $ulDoneCount/$ulTotalCount（联网后自动继续）"
                    ulWaitingWifi ->
                        "等待 Wi-Fi · 备份 $ulDoneCount/$ulTotalCount（联网后自动继续）"
                    else -> "正在备份 $ulDoneCount/$ulTotalCount"
                })
            }
            title = "EasySave 传输中"
            text = activeParts.joinToString(" · ")
            pct = when {
                dlWaiting || ulWaitingNetwork || ulWaitingWifi -> null
                dlSnap.activeCount > 0 && ulSummary.activeCount > 0 -> dlPct ?: ulPct
                dlSnap.activeCount > 0 -> dlPct
                else -> ulPct
            }
            openRoute = if (ulSummary.activeCount > 0 && dlSnap.activeCount == 0) "upload_queue" else null
        }
        nm.notify(NOTIFICATION_ID, buildNotification(title, text, pct, openRoute, ongoing = true))
    }

    private fun showSummaryNotification(
        nm: NotificationManager,
        dlSnap: TransferNotificationSnapshot,
        ulSummary: com.james.easysave.drive.DriveNotificationSummary,
    ) {
        val dlTotalCount = dlSnap.totalCount
        val dlDoneCount = dlSnap.doneCount
        val ulDoneCount = ulSummary.doneCount
        val ulFailedCount = ulSummary.failedCount

        val doneParts = mutableListOf<String>()
        if (dlTotalCount > 0) {
            if (dlSnap.postCount > 0) {
                doneParts.add("已下载 ${dlSnap.postCount} 个帖子（$dlDoneCount 项）")
            } else {
                doneParts.add("已下载 $dlDoneCount 项")
            }
        }
        if (ulDoneCount > 0) {
            doneParts.add("已备份 $ulDoneCount 项")
        }
        val title = "EasySave 传输完成"
        val summaryLine = if (doneParts.isEmpty()) "已完成传输" else doneParts.joinToString(" · ")
        // A real failure (404, sniff mismatch, import error…) is reported on
        // the summary and tapping it opens the download queue. A
        // waiting-for-network job is not a failure and never lands here.
        val dlFailedCount = dlSnap.failedCount
        val lines = mutableListOf(summaryLine)
        if (dlFailedCount > 0) lines.add("$dlFailedCount 个帖子下载失败，点击查看")
        if (ulFailedCount > 0) lines.add("$ulFailedCount 项备份失败，点击查看")
        val text = lines.joinToString("\n")
        val openRoute = when {
            dlFailedCount > 0 -> "download_queue"
            ulFailedCount > 0 -> "upload_queue"
            ulDoneCount > 0 && dlTotalCount == 0 -> "upload_queue"
            else -> null
        }
        nm.notify(NOTIFICATION_ID, buildNotification(title, text, null, openRoute, ongoing = true))
        nm.notify(SUMMARY_NOTIFICATION_ID, buildNotification(title, text, null, openRoute, ongoing = false))
    }

    private fun startForegroundNotification() {
        if (!isForegroundStarted) {
            val notification = buildNotification()
            val fgsType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            } else {
                0
            }
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, fgsType)
            isForegroundStarted = true
        }
    }

    fun onIdleChanged(@Suppress("UNUSED_PARAMETER") isIdle: Boolean) {
        checkCombinedIdle()
    }

    private fun canStopWhenIdle(): Boolean = scheduler.notificationSnapshot.isIdle &&
        (com.james.easysave.drive.DriveUploadChannels.getSchedulerOrNull()?.notificationSnapshot?.isIdle != false)

    fun checkCombinedIdle() {
        mainHandler.post {
            val combinedIdle = canStopWhenIdle()
            if (combinedIdle) {
                MainThreadLagMonitor.stop()
                // Refresh right away so the "传输中 x/y" line is replaced by
                // the summary within the same second the round ended, instead
                // of waiting for the next (never coming) progress event.
                updateCombinedNotification()
                if (idleRunnable == null) {
                    TransferLog.i("No active transfer tasks, 60s idle countdown started")
                    val runnable = Runnable {
                        idleRunnable = null
                        if (!canStopWhenIdle()) return@Runnable
                        TransferLog.i("idle stop: 60s idle timeout reached without active tasks → stopSelf")
                        MainThreadLagMonitor.stop()
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopSelf()
                    }
                    idleRunnable = runnable
                    mainHandler.postDelayed(runnable, IDLE_STOP_DELAY_MS)
                }
            } else {
                MainThreadLagMonitor.start(serviceScope)
                idleRunnable?.let {
                    mainHandler.removeCallbacks(it)
                    idleRunnable = null
                    TransferLog.i("Active transfer tasks present, 60s idle countdown cancelled")
                }
            }
        }
    }

    /**
     * Android 15 (API 35) 起系统对 dataSync 前台服务 24 小时内限 6 小时：
     * 停止所有写入，任务转 interrupted，原因 fgs_timeout，然后 stopSelf()。
     */
    override fun onTimeout(startId: Int, fgsType: Int) {
        super.onTimeout(startId, fgsType)
        TransferLog.w("onTimeout reached for dataSync service (startId=$startId, fgsType=$fgsType). Transitioning all running jobs to interrupted with reason fgs_timeout.")
        scheduler.onTimeout("fgs_timeout")
        MainThreadLagMonitor.stop()
        stopSelf()
    }

    override fun onDestroy() {
        TransferLog.i("TransferService destroying")
        networkMonitor?.stop()
        networkMonitor = null
        MainThreadLagMonitor.stop()
        idleRunnable?.let { mainHandler.removeCallbacks(it) }
        serviceScope.cancel()
        instance = null
        super.onDestroy()
    }
}
