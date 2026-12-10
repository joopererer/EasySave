package com.james.easysave.drive

import android.content.Context
import com.james.easysave.transfer.DriveRestoreQueue
import com.james.easysave.transfer.TransferScheduler
import com.james.easysave.transfer.TransferStore
import java.io.File
import java.security.MessageDigest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveViewCacheTest {
    private lateinit var context: Context
    private lateinit var cacheDir: File
    private lateinit var server: MockWebServer

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
        cacheDir = File(context.cacheDir, "drive_view_test_${System.nanoTime()}").apply { mkdirs() }
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
        cacheDir.deleteRecursively()
    }

    private fun md5Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private val fakeTokens = object : DriveTokenProvider {
        override suspend fun getAccessToken(): String = "test_token"
        override suspend fun refreshAccessToken(failedToken: String): String = "test_token_2"
    }

    @Test
    fun wifiOnlySkipsNetworkAndAllowMobileDownloadsAndCaches() = runBlocking {
        val payload = "original-image-bytes-1234567890".toByteArray()
        val expectedMd5 = md5Hex(payload)
        val cache = DriveViewCache(
            directory = cacheDir,
            apiBaseUrl = server.url("/"),
        )

        // 1. Cellular + wifiOnly + allowMobile=false -> waiting_wifi, 0 HTTP requests.
        val waiting = cache.loadOriginal(
            assetId = "xhs:p1#1:main",
            driveFileId = "drv_view_1",
            tokenProvider = fakeTokens,
            allowMobile = false,
            isWifiOnly = { true },
            isUnmeteredNetwork = { false },
            expectedSizeHint = payload.size.toLong(),
            expectedMd5Hint = expectedMd5,
        )
        assertEquals("waiting_wifi", waiting.status)
        assertEquals(payload.size.toLong(), waiting.expectedBytes)
        assertEquals(0, server.requestCount)

        // 2. User taps "查看原图" (allowMobile=true) -> downloads, verifies MD5, caches.
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(Buffer().write(payload)),
        )
        val loaded = cache.loadOriginal(
            assetId = "xhs:p1#1:main",
            driveFileId = "drv_view_1",
            tokenProvider = fakeTokens,
            allowMobile = true,
            isWifiOnly = { true },
            isUnmeteredNetwork = { false },
            expectedSizeHint = payload.size.toLong(),
            expectedMd5Hint = expectedMd5,
        )
        assertEquals("ok", loaded.status)
        assertEquals("network", loaded.source)
        assertNotNull(loaded.path)
        assertTrue(File(loaded.path!!).exists())
        assertEquals(1, server.requestCount)

        // 3. Second call hits cache even on cellular with allowMobile=false.
        val hit = cache.loadOriginal(
            assetId = "xhs:p1#1:main",
            driveFileId = "drv_view_1",
            tokenProvider = fakeTokens,
            allowMobile = false,
            isWifiOnly = { true },
            isUnmeteredNetwork = { false },
            expectedSizeHint = payload.size.toLong(),
            expectedMd5Hint = expectedMd5,
        )
        assertEquals("ok", hit.status)
        assertEquals("cache", hit.source)
        assertEquals(1, server.requestCount)
    }

    @Test
    fun md5MismatchDiscardsDownload() = runBlocking {
        val payload = "corrupted-bytes".toByteArray()
        val cache = DriveViewCache(
            directory = cacheDir,
            apiBaseUrl = server.url("/"),
        )
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody(Buffer().write(payload)),
        )

        val res = cache.loadOriginal(
            assetId = "xhs:p2#1:main",
            driveFileId = "drv_bad_md5",
            tokenProvider = fakeTokens,
            allowMobile = true,
            isWifiOnly = { false },
            isUnmeteredNetwork = { true },
            expectedSizeHint = payload.size.toLong(),
            expectedMd5Hint = "00000000000000000000000000000000",
        )
        assertEquals("md5_mismatch", res.status)
        assertFalse(cache.fileFor("drv_bad_md5").exists())
        assertNull(cache.getVerifiedFileIfPresent("drv_bad_md5"))
    }

    @Test
    fun lruEvictsOldestFilesAboveMaxBytes() {
        var clock = 1_000L
        val cache = DriveViewCache(
            directory = cacheDir,
            maxBytes = 20L,
            nowMs = { clock },
        )
        val f1 = cache.fileFor("f1").apply {
            writeBytes(ByteArray(12))
            setLastModified(1_000L)
        }
        val f2 = cache.fileFor("f2").apply {
            writeBytes(ByteArray(12))
            setLastModified(2_000L)
        }
        clock = 3_000L
        cache.evictToLimit()
        assertFalse(f1.exists())
        assertTrue(f2.exists())
    }

    @Test
    fun restoreQueueReusesVerifiedDriveViewCacheFile() {
        val payload = "cached-original-for-restore".toByteArray()
        val md5 = md5Hex(payload)
        val viewCache = DriveViewCache(directory = cacheDir)
        val cachedFile = viewCache.fileFor("drv_reuse_1").apply {
            writeBytes(payload)
        }

        context.getSharedPreferences("drive_prototype_prefs", Context.MODE_PRIVATE).edit()
            .putString("account_email", "reuse@example.com")
            .putBoolean("has_drive_scope", true)
            .putBoolean("needs_reauth", false)
            .commit()

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val driveStore = DriveUploadStore(context)
        val transferStore = TransferStore(context)
        val scheduler = TransferScheduler(transferStore, scope = scope)
        try {
            driveStore.upsertJob(
                DriveUploadJob(
                    assetId = "xhs:p_reuse#1:main",
                    mediaId = "",
                    platform = "xhs",
                    postId = "p_reuse",
                    itemIndex = 1,
                    role = "main",
                    fileName = "reuse.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = 1_700_000_000_000L,
                    expectedSize = payload.size.toLong(),
                    uploadedBytes = payload.size.toLong(),
                    state = DriveJobState.DONE,
                    driveFileId = "drv_reuse_1",
                    md5 = md5,
                ),
            )
            val queue = DriveRestoreQueue(
                context = context,
                scheduler = scheduler,
                availableSpace = { 1_000_000_000L },
                viewCache = viewCache,
            )
            val jobIds = queue.enqueue(
                listOf(
                    mapOf(
                        "platform" to "xhs",
                        "postId" to "p_reuse",
                        "itemIndex" to 1,
                        "role" to "main",
                        "live" to false,
                        "filename" to "reuse.jpg",
                        "savedAt" to 1_700_000_000_000L,
                        "mime" to "image/jpeg",
                    ),
                ),
            )
            assertEquals(1, jobIds.size)
            val metaFile = File(File(context.filesDir, "transfers"), "${jobIds.single()}.meta")
            val meta = com.james.easysave.transfer.TransferMeta.read(metaFile)
            assertNotNull(meta)
            assertEquals(cachedFile.absolutePath, meta!!.localSourcePath)
        } finally {
            scheduler.shutdown()
            scope.cancel()
            driveStore.close()
            transferStore.close()
        }
    }
}
