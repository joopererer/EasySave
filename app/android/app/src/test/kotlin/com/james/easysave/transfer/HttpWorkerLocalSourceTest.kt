package com.james.easysave.transfer

import kotlinx.coroutines.runBlocking
import mockwebserver3.MockWebServer
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File

class HttpWorkerLocalSourceTest {

    private lateinit var testDir: File
    private lateinit var server: MockWebServer

    @Before
    fun setUp() {
        testDir = File("build/tmp/test_local_source_${System.currentTimeMillis()}").apply { mkdirs() }
        server = MockWebServer()
        server.start()
        TransferParamsRegistry.clear()
    }

    @After
    fun tearDown() {
        try {
            server.close()
        } catch (_: Throwable) {}
        testDir.deleteRecursively()
        TransferParamsRegistry.clear()
    }

    @Test
    fun `localSourcePath skips HTTP download, reports progress, and writes part and meta`() = runBlocking {
        val localFile = File(testDir, "cached_hd.jpg")
        val payload = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 1, 2, 3, 4, 5)
        localFile.writeBytes(payload)

        val jobId = "local_cache_job_1"
        val job = TransferJob(
            jobId = jobId,
            direction = Direction.DOWNLOAD,
            category = JobCategory.IMAGE,
            state = JobState.RUNNING,
            platform = "xiaohongshu",
            postId = "post_1",
            itemIndex = 1,
            mime = "image/jpeg",
        )
        TransferParamsRegistry.set(
            jobId,
            TransferDownloadParams(
                url = server.url("/should_not_be_called.jpg").toString(),
                mime = "image/jpeg",
                policyKey = "xiaohongshu",
                provenance = mapOf("platform" to "xiaohongshu", "sourceId" to "post_1", "itemIndex" to 1),
                localSourcePath = localFile.absolutePath,
            )
        )

        val worker = HttpWorker(
            client = OkHttpClient(),
            transfersDir = File(testDir, "transfers"),
            spaceChecker = { 500L * 1024L * 1024L },
        )

        val progressEvents = mutableListOf<Pair<Long, Long>>()
        val result = worker.execute(job) { read, total ->
            progressEvents.add(read to total)
        }

        assertTrue("Expected WorkerResult.Success, got $result", result is WorkerResult.Success)
        assertEquals("local_cache_reuse", (result as WorkerResult.Success).message)
        assertEquals(0, server.requestCount)
        assertEquals(listOf(payload.size.toLong() to payload.size.toLong()), progressEvents)

        val partFile = File(testDir, "transfers/$jobId.part")
        assertTrue(partFile.exists())
        assertArrayEquals(payload, partFile.readBytes())

        val meta = TransferMeta.read(File(testDir, "transfers/$jobId.meta"))
        assertEquals(payload.size.toLong(), meta?.total)
        assertEquals(localFile.absolutePath, meta?.localSourcePath)
    }
}
