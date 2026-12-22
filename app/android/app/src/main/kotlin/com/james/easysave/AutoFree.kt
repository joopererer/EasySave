package com.james.easysave

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.PeriodicWorkRequest
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import com.james.easysave.drive.DriveUploadChannels
import com.james.easysave.transfer.TransferStore
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock

/**
 * Background check of the auto-free reminder: system jobs, the facts a check
 * needs and the reminder itself. Nothing here can delete a file; the check
 * (Dart, `autoFreeMain`) only counts.
 */
internal object AutoFree {
    const val PERIODIC = "auto_free_periodic"
    const val CHARGING = "auto_free_charging_wifi"
    const val REFRESH = "auto_free_refresh"
    const val DEVELOPER = "auto_free_dev"
    const val SOURCE = "source"
    const val ROUTE = "auto_free_preview"
    const val CHANNEL_ID = "auto_free_reminder"
    const val NOTIFICATION_ID = 7101
    private const val TAG = "AutoFree"
    private const val REFRESH_GAP_MS = 6 * 60 * 60 * 1000L

    fun register(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, "easysave/auto_free").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "apply" -> {
                        if (call.argument<Boolean>("dismiss") == true) dismiss(app)
                        if (call.argument<Boolean>("enabled") == true) schedule(app) else cancel(app)
                        if (call.argument<Boolean>("refresh") == true) refresh(app)
                        result.success(true)
                    }
                    "dismiss" -> {
                        dismiss(app)
                        result.success(true)
                    }
                    "notificationsEnabled" -> result.success(notificationsEnabled(app))
                    "openNotificationSettings" -> {
                        context.startActivity(notificationSettings(app))
                        result.success(true)
                    }
                    "runNow" -> result.success(
                        runNow(app, call.argument<Boolean>("simulateLow") == true)
                    )
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("AUTO_FREE", e.javaClass.simpleName, null)
            }
        }
    }

    /** Idempotent: jobs that exist keep their timing, across restarts too. */
    fun schedule(context: Context) {
        val work = WorkManager.getInstance(context)
        work.enqueueUniquePeriodicWork(
            PERIODIC, ExistingPeriodicWorkPolicy.KEEP, periodic("periodic", Constraints.NONE)
        )
        work.enqueueUniquePeriodicWork(
            CHARGING, ExistingPeriodicWorkPolicy.KEEP,
            periodic(
                "charging",
                Constraints.Builder()
                    .setRequiresCharging(true)
                    .setRequiredNetworkType(NetworkType.UNMETERED)
                    .build(),
            ),
        )
    }

    // Every 6 hours for both: the daily and weekly limits are stamps in the
    // history database, so a missed window is made up at the next one.
    private fun periodic(source: String, constraints: Constraints) =
        PeriodicWorkRequest.Builder(AutoFreeWorker::class.java, 6, TimeUnit.HOURS)
            .setInitialDelay(1, TimeUnit.HOURS)
            .setConstraints(constraints)
            .setInputData(input(source))
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15, TimeUnit.MINUTES)
            .build()

    private fun input(source: String) = Data.Builder().putString(SOURCE, source).build()

    fun cancel(context: Context) {
        val work = WorkManager.getInstance(context)
        for (name in listOf(PERIODIC, CHARGING, REFRESH, DEVELOPER)) work.cancelUniqueWork(name)
    }

    /** Catch-up after a return to the app, in case the system held jobs back. */
    fun refresh(context: Context, now: Long = System.currentTimeMillis()) {
        val prefs = context.getSharedPreferences("auto_free", Context.MODE_PRIVATE)
        val last = prefs.getLong("refresh_at", 0)
        if (now >= last && now - last < REFRESH_GAP_MS) return
        prefs.edit().putLong("refresh_at", now).apply()
        WorkManager.getInstance(context).enqueueUniqueWork(
            REFRESH, ExistingWorkPolicy.KEEP,
            OneTimeWorkRequest.Builder(AutoFreeWorker::class.java)
                .setInitialDelay(1, TimeUnit.MINUTES)
                .setInputData(input("refresh"))
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15, TimeUnit.MINUTES)
                .build(),
        )
    }

    fun runNow(context: Context, simulateLow: Boolean): Boolean {
        if (!isDevelopment(context)) return false
        WorkManager.getInstance(context).enqueueUniqueWork(
            DEVELOPER, ExistingWorkPolicy.REPLACE,
            OneTimeWorkRequest.Builder(AutoFreeWorker::class.java)
                .setInputData(input(if (simulateLow) "dev_low" else "dev"))
                .build(),
        )
        return true
    }

    /** Debug builds and `-dev` packages. */
    fun isDevelopment(context: Context): Boolean =
        context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0 ||
            runCatching {
                context.packageManager.getPackageInfo(context.packageName, 0).versionName
            }.getOrNull()?.endsWith("-dev") == true

    fun conditions(context: Context, source: String): Map<String, Any?> {
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val network = runCatching {
            manager?.activeNetwork?.let(manager::getNetworkCapabilities)
        }.getOrNull()
        // The volume photos and videos are saved to.
        val storage = runCatching {
            StatFs(Environment.getExternalStorageDirectory().path)
        }.getOrNull()
        return mapOf(
            "source" to source,
            "freeBytes" to (storage?.availableBytes ?: 0L),
            "totalBytes" to (storage?.totalBytes ?: 0L),
            "unmetered" to (network != null &&
                network.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) &&
                network.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)),
            "wifi" to (network?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true),
            "charging" to ((battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0),
            // Unknown counts as low: it only postpones the costly part.
            "batteryLow" to (level < 0 || scale <= 0 || level * 100 <= scale * 15),
            "notifications" to notificationsEnabled(context),
        )
    }

    /** Posts with a download or a restore under way, as `platform:postId`. */
    fun activePosts(context: Context): List<String> = TransferStore(context).use { store ->
        store.getAllJobs().filter { !it.state.isTerminal }
            .mapNotNull { job ->
                job.platform?.let { "${it.trim().lowercase()}:${job.postId}" }
            }.distinct()
    }

    fun notificationsEnabled(context: Context): Boolean {
        val manager = NotificationManagerCompat.from(context)
        if (!manager.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
        val channel = manager.getNotificationChannel(CHANNEL_ID) ?: return true
        return channel.importance != NotificationManager.IMPORTANCE_NONE
    }

    private fun notificationSettings(context: Context): Intent =
        (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}"))
        }).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    /** One reminder at a time; its only action is opening the list. */
    fun notify(context: Context, title: String, body: String): Boolean {
        if (!notificationsEnabled(context)) return false
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "空间释放提醒", NotificationManager.IMPORTANCE_DEFAULT)
            )
        }
        val open = Intent(context, MainActivity::class.java)
            .addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
            .putExtra("open_route", ROUTE)
        manager.notify(
            NOTIFICATION_ID,
            NotificationCompat.Builder(context, CHANNEL_ID)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(body))
                .setSmallIcon(R.drawable.ic_stat_easysave)
                .setContentIntent(
                    PendingIntent.getActivity(
                        context, NOTIFICATION_ID, open,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )
                )
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setAutoCancel(true)
                .build(),
        )
        return true
    }

    fun dismiss(context: Context) = NotificationManagerCompat.from(context).cancel(NOTIFICATION_ID)

    /** One check at a time, whichever jobs come due together. */
    val running = ReentrantLock()

    /** Tests replace the engine; the real one needs a device. */
    @Volatile
    var engineForTesting: ((Context, String, (Boolean) -> Unit) -> CheckEngine)? = null

    fun start(context: Context, source: String, done: (Boolean) -> Unit): CheckEngine =
        engineForTesting?.invoke(context, source, done) ?: FlutterCheckEngine(context, source, done)

    fun log(message: String) = NativeLog.i(TAG, "[FREE] $message")
}

internal interface CheckEngine {
    fun cancel()
    fun destroy()
}

/** A headless engine for a single check. Created and used on the main thread. */
private class FlutterCheckEngine(
    context: Context,
    source: String,
    done: (Boolean) -> Unit,
) : CheckEngine {
    private val engine: FlutterEngine
    private val channel: MethodChannel

    init {
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(context)
        loader.ensureInitializationComplete(context, null)
        // Only what a check reads. The download, player and preview plugins
        // keep per-process state that belongs to the app's own engines.
        engine = FlutterEngine(context, null, false)
        engine.plugins.add(com.tekartik.sqflite.SqflitePlugin())
        engine.plugins.add(io.flutter.plugins.sharedpreferences.SharedPreferencesPlugin())
        val messenger = engine.dartExecutor.binaryMessenger
        NativeLog.register(context, messenger)
        MediaStoreBridge.register(context, messenger)
        DriveUploadChannels.registerReadOnly(context, messenger)
        channel = MethodChannel(messenger, "easysave/auto_free_worker")
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "conditions" -> result.success(AutoFree.conditions(context, source))
                    "activePosts" -> result.success(AutoFree.activePosts(context))
                    "notify" -> result.success(
                        AutoFree.notify(
                            context,
                            call.argument<String>("title").orEmpty(),
                            call.argument<String>("body").orEmpty(),
                        )
                    )
                    "dismiss" -> {
                        AutoFree.dismiss(context)
                        result.success(null)
                    }
                    "done" -> {
                        result.success(null)
                        done(call.arguments == true)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("AUTO_FREE", e.javaClass.simpleName, null)
            }
        }
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "autoFreeMain")
        )
    }

    override fun cancel() = channel.invokeMethod("cancel", null)
    override fun destroy() {
        channel.setMethodCallHandler(null)
        engine.destroy()
    }
}

class AutoFreeWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    private val main = Handler(Looper.getMainLooper())
    private val finished = CountDownLatch(1)
    @Volatile private var engine: CheckEngine? = null
    @Volatile private var succeeded = false

    override fun doWork(): Result {
        val source = inputData.getString(AutoFree.SOURCE) ?: "periodic"
        val developer = source.startsWith("dev")
        if (developer && !AutoFree.isDevelopment(applicationContext)) return Result.success()
        AutoFree.running.lock()
        try {
            if (isStopped) return Result.success()
            AutoFree.log("worker_start source=$source attempt=$runAttemptCount")
            main.post {
                try {
                    engine = AutoFree.start(applicationContext, source) { ok ->
                        succeeded = ok
                        finished.countDown()
                    }
                    // Stopped while the engine was starting.
                    if (isStopped) engine?.cancel()
                } catch (e: Throwable) {
                    AutoFree.log("engine_failed type=${e.javaClass.simpleName}")
                    finished.countDown()
                }
            }
            // The system allows ten minutes. A check that is told to stop ends
            // at its next post, so the database is not left mid-write.
            if (!finished.await(8, TimeUnit.MINUTES)) {
                main.post { engine?.cancel() }
                finished.await(30, TimeUnit.SECONDS)
            }
            val destroyed = CountDownLatch(1)
            main.post {
                runCatching { engine?.destroy() }
                engine = null
                destroyed.countDown()
            }
            destroyed.await(10, TimeUnit.SECONDS)
            AutoFree.log("worker_end source=$source ok=$succeeded")
        } finally {
            AutoFree.running.unlock()
        }
        return if (succeeded || developer || runAttemptCount >= 3) Result.success() else Result.retry()
    }

    override fun onStopped() {
        main.post { engine?.cancel() }
    }
}
