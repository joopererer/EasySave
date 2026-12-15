package com.james.easysave.transfer

import com.james.easysave.MediaStoreBridge
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TransferShutdownTest {
    @Test fun shutdownWaitsForDispatchBeforeClosingStoreAndRejectsLateWrites() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val executor = Executors.newSingleThreadExecutor()
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val closing = CountDownLatch(1)
        TransferStore(RuntimeEnvironment.getApplication()).use { store ->
            val db = store.writableDatabase
            val scheduler = TransferScheduler(store, scope = scope, eventListener = {
                // Pause after insert and before dispatchNext calls updateJobState.
                entered.countDown()
                resume.await(10, TimeUnit.SECONDS)
            })
            try {
                scheduler.send(SchedulerEvent.Enqueue(TransferJob("first")))
                assertTrue(entered.await(5, TimeUnit.SECONDS))
                val stopped = executor.submit {
                    closing.countDown()
                    scheduler.shutdown()
                    store.close()
                }
                assertTrue(closing.await(5, TimeUnit.SECONDS))
                try {
                    stopped.get(250, TimeUnit.MILLISECONDS)
                    fail("shutdown returned while the actor still had a pending write")
                } catch (_: java.util.concurrent.TimeoutException) {
                    assertTrue(db.isOpen)
                }
                resume.countDown()
                stopped.get(5, TimeUnit.SECONDS)
                scheduler.send(SchedulerEvent.Enqueue(TransferJob("late")))
                assertFalse(db.isOpen)
                assertEquals(0, scheduler.activeProcessors.get())
                assertTrue(scope.isActive)
                assertTrue(scope.coroutineContext[Job]!!.children.none())
                assertTrue(scheduler.jobsSnapshot.none { it.jobId == "late" })
                assertTrue(scheduler.jobsSnapshot.any { it.jobId == "first" && it.state == JobState.QUEUED })
            } finally {
                resume.countDown()
                scheduler.shutdown()
                executor.shutdownNow()
                scope.cancel()
            }
        }
    }

    @Test fun stuckWorkerTimesOutAndMainThreadNeverWaits() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val executor = Executors.newSingleThreadExecutor()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val timedOut = CountDownLatch(1)
        val previous = TransferLog.logListener
        val stuck = object : TransferWorker {
            override suspend fun execute(
                job: TransferJob,
                onProgress: suspend (Long, Long) -> Unit,
            ): WorkerResult {
                entered.countDown()
                release.await(15, TimeUnit.SECONDS) // Ignores coroutine cancellation.
                return WorkerResult.Success()
            }
        }
        TransferStore(RuntimeEnvironment.getApplication()).use { store ->
            val scheduler = TransferScheduler(store, scope = scope, workerFactory = { stuck })
            try {
                TransferLog.logListener = { if ("shutdown_timeout" in it) timedOut.countDown() }
                scheduler.send(SchedulerEvent.Enqueue(TransferJob("blocked")))
                assertTrue(entered.await(5, TimeUnit.SECONDS))
                assertSame(android.os.Looper.getMainLooper().thread, Thread.currentThread())
                val start = System.nanoTime()
                scheduler.shutdown()
                assertTrue(System.nanoTime() - start < TimeUnit.SECONDS.toNanos(1))
                executor.submit { scheduler.shutdown() }.get(5, TimeUnit.SECONDS)
                assertEquals(0L, timedOut.count)
                assertEquals(1L, release.count)
                assertTrue(store.writableDatabase.isOpen)
            } finally {
                release.countDown()
                runBlocking { withTimeout(5_000) { scope.coroutineContext[Job]!!.cancelAndJoin() } }
                TransferLog.logListener = previous
                executor.shutdownNow()
            }
        }
    }

    @Test fun diagnosticDirectoryNeverExposesNames() {
        assertEquals("system_trash", MediaStoreBridge.diagnosticDirectory("MIUI/Gallery/.trashBin", true))
        assertEquals("hidden", MediaStoreBridge.diagnosticDirectory("MIUI/Gallery/.trashBin", false))
        assertEquals("app_folder", MediaStoreBridge.diagnosticDirectory("Movies/EasySave/", false))
        assertEquals("download", MediaStoreBridge.diagnosticDirectory("Download/private", false))
        assertEquals("other", MediaStoreBridge.diagnosticDirectory("Pictures/private", false))
        assertEquals("unknown", MediaStoreBridge.diagnosticDirectory(null, false))
    }
}
