package com.james.easysave

import android.app.NotificationManager
import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.os.Looper
import androidx.work.Configuration
import androidx.work.Data
import androidx.work.NetworkType
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AutoFreeTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val notifications
        get() = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    private lateinit var work: WorkManagerImpl

    @Before
    fun setUp() {
        // The singleton would keep the closed database of the test before.
        // Without the name it takes the test JVM for a secondary process and
        // runs nothing.
        work = WorkManagerImpl(
            context,
            Configuration.Builder()
                .setDefaultProcessName(android.app.Application.getProcessName())
                .build(),
        )
        WorkManagerImpl.setDelegate(work)
    }

    @After
    fun tearDown() {
        AutoFree.engineForTesting = null
        work.cancelAllWork().result.get(10, TimeUnit.SECONDS)
        WorkManagerImpl.setDelegate(null)
        work.closeDatabase()
    }

    private fun jobs(name: String): List<WorkInfo> =
        WorkManager.getInstance(context).getWorkInfosForUniqueWork(name).get(10, TimeUnit.SECONDS)

    private fun waiting(name: String) = jobs(name).filter { !it.state.isFinished }

    @Test
    fun schedulingTwiceKeepsOneJobEach_andCancelRemovesThem() {
        AutoFree.schedule(context)
        val first = waiting(AutoFree.PERIODIC).single().id
        AutoFree.schedule(context)
        assertEquals(first, waiting(AutoFree.PERIODIC).single().id)
        assertEquals(Constraints.none, waiting(AutoFree.PERIODIC).single().constraints)
        val charging = waiting(AutoFree.CHARGING).single().constraints
        assertTrue(charging.requiresCharging())
        assertEquals(NetworkType.UNMETERED, charging.requiredNetworkType)
        AutoFree.cancel(context)
        assertTrue(waiting(AutoFree.PERIODIC).isEmpty())
        assertTrue(waiting(AutoFree.CHARGING).isEmpty())
    }

    @Test
    fun catchUpRunsAtMostEverySixHours() {
        val hour = 3_600_000L
        AutoFree.refresh(context, 100 * hour)
        val first = waiting(AutoFree.REFRESH).single().id
        WorkManager.getInstance(context).cancelUniqueWork(AutoFree.REFRESH).result.get(10, TimeUnit.SECONDS)
        AutoFree.refresh(context, 105 * hour)
        assertTrue(waiting(AutoFree.REFRESH).isEmpty())
        AutoFree.refresh(context, 106 * hour)
        assertTrue(waiting(AutoFree.REFRESH).single().id != first)
    }

    @Test
    fun reminderOpensTheListAndHasNoOtherAction() {
        assertTrue(AutoFree.notify(context, "标题", "正文"))
        val shown = shadowOf(notifications).getNotification(AutoFree.NOTIFICATION_ID)
        assertEquals(AutoFree.CHANNEL_ID, shown.channelId)
        assertNull(shown.actions)
        val intent = shadowOf(shown.contentIntent)
        assertTrue(intent.isActivityIntent)
        assertTrue(intent.isImmutable)
        assertEquals(MainActivity::class.java.name, intent.savedIntent.component?.className)
        assertEquals(AutoFree.ROUTE, intent.savedIntent.getStringExtra("open_route"))
        // A second one replaces it.
        AutoFree.notify(context, "标题", "新正文")
        assertEquals(1, shadowOf(notifications).size())
        AutoFree.dismiss(context)
        assertEquals(0, shadowOf(notifications).size())
    }

    @Test
    fun withoutPermissionNothingIsShown() {
        shadowOf(notifications).setNotificationsEnabled(false)
        assertFalse(AutoFree.notificationsEnabled(context))
        assertFalse(AutoFree.notify(context, "标题", "正文"))
        assertEquals(0, shadowOf(notifications).size())
        assertEquals(false, AutoFree.conditions(context, "dev")["notifications"])
    }

    @Test
    fun developerRunsAreRefusedInReleasePackages() {
        val info = context.applicationInfo
        val flags = info.flags
        val packages = shadowOf(context.packageManager)
        fun version(name: String) = packages.installPackage(PackageInfo().apply {
            packageName = context.packageName
            versionName = name
            applicationInfo = info
        })
        try {
            info.flags = flags and ApplicationInfo.FLAG_DEBUGGABLE.inv()
            version("1.19.0")
            assertFalse(AutoFree.runNow(context, simulateLow = false))
            assertTrue(jobs(AutoFree.DEVELOPER).isEmpty())
            version("1.19.0-dev")
            assertTrue(AutoFree.isDevelopment(context))
        } finally {
            info.flags = flags
        }
    }

    private class FakeEngine(private val onCancel: () -> Unit = {}) : CheckEngine {
        @Volatile var destroyed = false
        override fun cancel() = onCancel()
        override fun destroy() { destroyed = true }
    }

    private fun run(source: String, start: (Context, String, (Boolean) -> Unit) -> CheckEngine): WorkInfo.State {
        AutoFree.engineForTesting = start
        val request = androidx.work.OneTimeWorkRequest.Builder(AutoFreeWorker::class.java)
            .setInputData(Data.Builder().putString(AutoFree.SOURCE, source).build())
            .build()
        val work = WorkManager.getInstance(context)
        work.enqueue(request).result.get(10, TimeUnit.SECONDS)
        val deadline = System.currentTimeMillis() + 10_000
        while (System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            val info = work.getWorkInfoById(request.id).get(10, TimeUnit.SECONDS)!!
            if (info.state.isFinished || (info.state == WorkInfo.State.ENQUEUED && info.runAttemptCount > 0)) {
                return info.state
            }
            Thread.sleep(20)
        }
        error("work did not run")
    }

    @Test
    fun workerDestroysItsEngine_andRetriesOnlyAFailedCheck() {
        val good = FakeEngine()
        assertEquals(WorkInfo.State.SUCCEEDED, run("periodic") { _, source, done ->
            assertEquals("periodic", source)
            done(true)
            good
        })
        assertTrue(good.destroyed)
        val bad = FakeEngine()
        assertEquals(WorkInfo.State.ENQUEUED, run("periodic") { _, _, done -> done(false); bad })
        assertTrue(bad.destroyed)
        assertEquals(WorkInfo.State.SUCCEEDED, run("dev") { _, _, _ -> error("no engine") })
    }
}

private object Constraints {
    val none: androidx.work.Constraints = androidx.work.Constraints.NONE
}
