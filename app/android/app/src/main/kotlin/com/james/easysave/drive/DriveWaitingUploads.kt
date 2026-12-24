package com.james.easysave.drive

import android.content.Context
import android.os.SystemClock
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import com.james.easysave.transfer.TransferService
import kotlinx.coroutines.runBlocking
import java.util.concurrent.TimeUnit

/**
 * Restarts uploads that wait for Wi-Fi or a network. TransferService listens to
 * the network only while it runs, and the queue can be waiting without it: after
 * the process was restarted, or once the system has stopped the service. So a
 * waiting task also leaves a system job behind that runs when the network fits,
 * even with the app closed.
 */
internal object DriveWaitingUploads {
    const val WORK = "drive_waiting_uploads"
    const val WIFI = "wifi"

    /** What the pending job waits for; null when there is none from this process. */
    private var requested: Boolean? = null

    /** Called for every task that starts waiting; one job covers them all. */
    @Synchronized
    fun request(context: Context, wifi: Boolean) {
        if (requested == wifi) return
        val type = if (wifi) NetworkType.UNMETERED else NetworkType.CONNECTED
        try {
            WorkManager.getInstance(context).enqueueUniqueWork(
                WORK,
                ExistingWorkPolicy.REPLACE,
                OneTimeWorkRequest.Builder(DriveWaitingWorker::class.java)
                    .setConstraints(Constraints.Builder().setRequiredNetworkType(type).build())
                    .setInputData(Data.Builder().putBoolean(WIFI, wifi).build())
                    .setBackoffCriteria(BackoffPolicy.LINEAR, 30, TimeUnit.SECONDS)
                    .build(),
            )
            requested = wifi
            DriveLog.d("[DRIVE] wait_job state=scheduled network=${type.name.lowercase()}")
        } catch (e: IllegalStateException) {
            DriveLog.w("[DRIVE] wait_job state=failed type=${e.javaClass.simpleName}")
        }
    }

    /** The running job stands for the pending one: a task that waits again must not replace it. */
    @Synchronized
    internal fun started(wifi: Boolean) {
        requested = wifi
    }

    @Synchronized
    internal fun ended() {
        requested = null
    }

    /** Restarts waiting uploads if the network fits. The service then shows and keeps them running. */
    fun resume(context: Context, source: String): Boolean {
        val scheduler = DriveUploadChannels.getSchedulerOrNull() ?: return false
        if (!scheduler.resumeWaiting()) return false
        DriveLog.d("[DRIVE] wait_resume source=$source")
        // Refused by the system in the background; the job keeps the process then.
        if (TransferService.instance == null) TransferService.startService(context.applicationContext)
        return true
    }
}

/** Runs once the network fits, and stays while uploads run: nothing else may keep the process. */
class DriveWaitingWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        val wifi = inputData.getBoolean(DriveWaitingUploads.WIFI, true)
        DriveWaitingUploads.started(wifi)
        DriveLog.d("[DRIVE] wait_job state=start attempt=$runAttemptCount")
        // In a new process this restores the queue, which starts by itself.
        val scheduler = DriveUploadChannels.getOrCreateScheduler(applicationContext)
        runBlocking { scheduler.awaitActorIdle() }
        DriveWaitingUploads.resume(applicationContext, "job")
        runBlocking { scheduler.awaitActorIdle() }
        // The system allows ten minutes.
        val until = SystemClock.elapsedRealtime() + TimeUnit.MINUTES.toMillis(9)
        while (!isStopped && scheduler.isBusy() && SystemClock.elapsedRealtime() < until) {
            try {
                Thread.sleep(500)
            } catch (_: InterruptedException) {
                break
            }
        }
        val busy = scheduler.isBusy()
        val waiting = scheduler.hasWaiting() && scheduler.queuePausedReason == null
        DriveLog.d("[DRIVE] wait_job state=end busy=$busy waiting=$waiting stopped=$isStopped")
        // A stopped job is run again by the system.
        if (isStopped) return Result.retry()
        if (busy || waiting && scheduler.wifiOnly == wifi) return Result.retry()
        DriveWaitingUploads.ended()
        // Also catches a task that began to wait just now.
        if (scheduler.hasWaiting() && scheduler.queuePausedReason == null) {
            DriveWaitingUploads.request(applicationContext, scheduler.wifiOnly)
        }
        return Result.success()
    }

    /** The network no longer fits: an upload under way must not go on over mobile data. */
    override fun onStopped() {
        DriveUploadChannels.getSchedulerOrNull()?.send(DriveSchedulerEvent.NetworkChanged(false))
    }
}
