package com.james.easysave.transfer

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DownloadCheckpointTest {
    @Test fun onlyPermanentRestoreFailureDropsTheCheckpoint() = runBlocking {
        val dir = kotlin.io.path.createTempDirectory("restore").toFile()
        val store = TransferStore(RuntimeEnvironment.getApplication(), "restore-checkpoint.db")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val scheduler = TransferScheduler(store, scope = scope, transfersDir = dir,
            workerFactory = { object : TransferWorker {
                override suspend fun execute(job: TransferJob, onProgress: suspend (Long, Long) -> Unit) =
                    WorkerResult.OtherError(job.jobId.removePrefix("drive-restore-"))
            } })
        try {
            for (reason in listOf("needs_auth", "md5_mismatch", "cloud_missing")) {
                val id = "drive-restore-$reason"
                val meta = File(dir, "$id.meta")
                val part = File(dir, "$id.part")
                TransferMeta.write(meta, TransferMeta("", driveRestore = org.json.JSONObject().put("assetId", "asset")))
                part.writeText("test")
                scheduler.send(SchedulerEvent.Enqueue(TransferJob(id)))
                withTimeout(5000) {
                    while (store.getJob(id)?.state != JobState.FAILED) delay(10)
                    val done = CompletableDeferred<Unit>()
                    scheduler.send(SchedulerEvent.GetSnapshot { done.complete(Unit) })
                    done.await()
                }
                assertEquals(reason != "cloud_missing", meta.exists())
                assertEquals(reason != "cloud_missing", part.exists())
                assertEquals(reason == "cloud_missing", store.missingAsset(id) == "asset")
            }
        } finally {
            scheduler.shutdown()
            scope.cancel()
            dir.deleteRecursively()
        }
    }

    @Test fun discardRechecksIdentityAndOnlyDeletesConfirmedFiles() = runBlocking {
        val dir = kotlin.io.path.createTempDirectory("checkpoint").toFile()
        val store = TransferStore(RuntimeEnvironment.getApplication(), "checkpoint.db")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val scheduler = TransferScheduler(store, scope = scope, transfersDir = dir,
            networkChecker = object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = false
            })
        val states = listOf(JobState.PAUSED, JobState.INTERRUPTED, JobState.STORAGE_FULL,
            JobState.WAITING_NETWORK, JobState.FAILED)
        try {
            for (state in states) {
                val id = "xfer_$state"
                store.insertOrReplace(TransferJob(id, state = state, createdAt = 1, updatedAt = 2))
                for (suffix in listOf("part","meta","final")) File(dir,"$id.$suffix").writeText("test")
            }
            scheduler.send(SchedulerEvent.RestoreFromStore)
            suspend fun discard(state: JobState, created: Long, updated: Long): Boolean {
                val response = CompletableDeferred<Boolean>()
                scheduler.send(SchedulerEvent.Discard("xfer_$state",created,updated) { response.complete(it) })
                return withTimeout(5000) { response.await() }
            }
            assertFalse(discard(JobState.PAUSED, 3, 2))
            assertFalse(discard(JobState.PAUSED, 1, 4))
            assertEquals(15, dir.listFiles()!!.size)
            assertTrue(discard(JobState.PAUSED, 1, 2))
            assertEquals(JobState.CANCELED, store.getJob("xfer_PAUSED")!!.state)
            assertEquals(12, dir.listFiles()!!.size)
            for (batch in listOf("old", "new")) {
                val key = "xfer_$batch"
                store.insertOrReplace(TransferJob(key, state = JobState.PAUSED, batchId = batch,
                    pairId = "same", createdAt = 1, updatedAt = 2))
                File(dir, "$key.part").writeText("test")
            }
            scheduler.send(SchedulerEvent.RestoreFromStore)
            val discarded = CompletableDeferred<Boolean>()
            scheduler.send(SchedulerEvent.Discard("xfer_old", 1, 2) { discarded.complete(it) })
            assertTrue(withTimeout(5000) { discarded.await() })
            assertTrue(File(dir, "xfer_new.part").exists())
            assertEquals(JobState.PAUSED, store.getJob("xfer_new")!!.state)
            assertTrue(discard(JobState.FAILED, 1, 2))
            assertNull(store.getJob("xfer_FAILED"))
            for (state in states.drop(1).dropLast(1)) {
                assertTrue(File(dir,"xfer_$state.part").exists())
                assertTrue(File(dir,"xfer_$state.meta").exists())
            }
        } finally {
            scheduler.shutdown()
            scope.cancel()
            dir.deleteRecursively()
        }
    }
}
