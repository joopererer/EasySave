package com.james.easysave

import android.app.Activity
import android.content.Context
import android.view.View
import com.james.easysave.transfer.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BubbleSettlementTest {
    @Test fun singleFileClearsWithoutAnotherBatch() = checkEnd(1, JobState.DONE)
    @Test fun lastOfThreeClearsWithoutAnotherBatch() = checkEnd(3, JobState.DONE)
    @Test fun failureClearsAfterError() = checkEnd(1, JobState.FAILED)
    @Test fun cancellationClearsImmediately() = checkEnd(1, JobState.CANCELED)

    private fun checkEnd(count: Int, end: JobState) = runBlocking {
        val activity = Robolectric.buildActivity(Activity::class.java).setup()
        val service = Robolectric.buildService(OverlayService::class.java).get()
        val field = OverlayService::class.java.getDeclaredField("bubble").apply { isAccessible = true }
        val view = field.type.getDeclaredConstructor(Context::class.java)
            .apply { isAccessible = true }.newInstance(activity.get()) as View
        field.set(service, view)
        activity.get().setContentView(view)
        fun read(key: String) = field.type.getDeclaredField(key).apply { isAccessible = true }.get(view)
        val store = TransferStore(activity.get(), "bubble-end.db")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val observed = mutableListOf<List<TransferJob>>()
        lateinit var scheduler: TransferScheduler
        scheduler = TransferScheduler(store, scope = scope, eventListener = { event ->
            // Read synchronously: the main thread can run before the actor returns.
            if (event is TransferEvent.StateChanged && event.to.isTerminal ||
                event is TransferEvent.Completed) observed.add(scheduler.jobsSnapshot)
        })
        suspend fun drain() {
            val done = CompletableDeferred<Unit>()
            scheduler.post(SchedulerEvent.CustomEvent(1) { done.complete(Unit) })
            withTimeout(10000) { done.await() }
        }
        try {
            val jobs = List(count) {
                TransferJob("job-$it", batchId = "batch", bytesRead = 86, totalBytes = 100,
                    state = if (end == JobState.CANCELED) JobState.RUNNING else JobState.FINISHING)
            }
            jobs.forEach { scheduler.post(SchedulerEvent.Enqueue(it)) }
            drain()
            service.renderTransferJobs(scheduler.jobsSnapshot)
            assertEquals(BubbleState.BUSY, read("state"))
            for (job in jobs) {
                if (end == JobState.CANCELED) {
                    scheduler.post(SchedulerEvent.Cancel(job.jobId))
                } else {
                    val result = if (end == JobState.FAILED) FinalizeOutcome.Failed("test")
                    else FinalizeOutcome.Success(
                        PublishedMedia(job.jobId, "file.jpg", "Pictures", "abc", 100, "bg"),
                        null, "embedded", true, 0, 0, 0, 0)
                    scheduler.post(SchedulerEvent.FinalizeResultEvent(job.jobId, result))
                }
                drain()
                assertTrue(observed.isNotEmpty())
                observed.forEach { service.renderTransferJobs(it) }
                observed.clear()
                if (job != jobs.last()) assertEquals(BubbleState.BUSY, read("state"))
            }
            val expected = when (end) {
                JobState.DONE -> BubbleState.DONE
                JobState.FAILED -> BubbleState.ERROR
                else -> BubbleState.IDLE
            }
            assertEquals(expected, read("state"))
            ShadowLooper.shadowMainLooper().idleFor(2501, TimeUnit.MILLISECONDS)
            assertEquals(BubbleState.IDLE, read("state"))
            assertEquals(0, read("total"))
            assertEquals(0, read("done"))
            assertNull(read("displayPercent"))
        } finally {
            withContext(Dispatchers.IO) { scheduler.shutdown() }
            scope.cancel()
            store.close()
            activity.get().deleteDatabase("bubble-end.db")
            activity.pause().stop().destroy()
        }
    }
}
