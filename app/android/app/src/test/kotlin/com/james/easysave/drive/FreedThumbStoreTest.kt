package com.james.easysave.drive

import android.net.Uri
import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [32])
class FreedThumbStoreTest {

    private val dummyToken = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "tok"
        override suspend fun refreshAccessToken(failedToken: String) = "tok"
    }

    @Test
    fun `atomic write creates target jpg without leaving tmp files and handles failed encoder`() = runBlocking {
        val dir = Files.createTempDirectory("freed-thumbs-atomic").toFile()
        try {
            val store = FreedThumbStore(dir)
            val data = byteArrayOf(10, 20, 30, 40)
            assertTrue(store.writeBytes("xhs:p1#1:main", data))
            assertTrue(store.exists("xhs:p1#1:main"))
            assertArrayEquals(data, store.read("xhs:p1#1:main"))
            val tmpFiles = dir.listFiles { f -> f.name.endsWith(".tmp") }.orEmpty()
            assertEquals(0, tmpFiles.size)

            val context = RuntimeEnvironment.getApplication()
            val ok = store.generateFromMedia(
                context = context,
                assetId = "xhs:p1#2:main",
                uri = Uri.parse("content://media/external/images/media/2"),
                mimeType = "image/jpeg",
            ) { _, _, _, _ -> false }
            assertFalse(ok)
            assertFalse(store.exists("xhs:p1#2:main"))
            assertEquals(0, dir.listFiles { f -> f.name.endsWith(".tmp") }.orEmpty().size)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `generateFromMedia handles image, video, and live still mime types`() = runBlocking {
        val dir = Files.createTempDirectory("freed-thumbs-types").toFile()
        try {
            val store = FreedThumbStore(dir)
            val context = RuntimeEnvironment.getApplication()
            val seenMimes = mutableListOf<String>()
            val encoder: (android.content.Context, Uri, String, File) -> Boolean = { _, _, mime, out ->
                seenMimes.add(mime)
                out.writeBytes(byteArrayOf(1, 2, 3))
                true
            }
            assertTrue(store.generateFromMedia(context, "xhs:p1#1:main", Uri.parse("content://media/1"), "image/jpeg", encoder))
            assertTrue(store.generateFromMedia(context, "xhs:p2#1:main", Uri.parse("content://media/2"), "video/mp4", encoder))
            assertTrue(store.generateFromMedia(context, "xhs:p3#1:main", Uri.parse("content://media/3"), "image/heic", encoder))
            assertEquals(listOf("image/jpeg", "video/mp4", "image/heic"), seenMimes)
            assertEquals(9L, store.totalBytes())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `300MB default cap and LRU eviction removes least recently accessed entry`() = runBlocking {
        assertEquals(300L * 1024 * 1024, FreedThumbStore.DEFAULT_MAX_BYTES)
        val dir = Files.createTempDirectory("freed-thumbs-lru").toFile()
        try {
            var clock = 1_700_000_000_000L
            val store = FreedThumbStore(dir, maxBytes = 6L, clock = { clock.also { clock += 2_000L } })
            assertTrue(store.writeBytes("a", byteArrayOf(1, 2, 3)))
            assertTrue(store.writeBytes("b", byteArrayOf(4, 5, 6)))
            // Touch "a" so "b" becomes least recently accessed
            assertNotNull(store.read("a"))
            // Adding "c" (3 bytes -> total 9 > 6) must evict "b", keeping "a" and "c"
            assertTrue(store.writeBytes("c", byteArrayOf(7, 8, 9)))

            assertTrue(store.exists("a"))
            assertFalse(store.exists("b"))
            assertTrue(store.exists("c"))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `clearing cacheDir does not delete filesDir freed_thumbs`() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        val freedDir = File(context.filesDir, "freed_thumbs")
        val store = FreedThumbStore(freedDir)
        try {
            assertTrue(store.writeBytes("xhs:keep#1:main", byteArrayOf(9, 8, 7)))
            File(context.cacheDir, "cloud_thumbs").apply {
                mkdirs()
                File(this, "temp.jpg").writeBytes(byteArrayOf(1, 2))
            }
            context.cacheDir.listFiles()?.forEach { it.deleteRecursively() }
            assertTrue(store.exists("xhs:keep#1:main"))
            assertArrayEquals(byteArrayOf(9, 8, 7), store.read("xhs:keep#1:main"))
        } finally {
            freedDir.deleteRecursively()
        }
    }

    @Test
    fun `loadWithSource prioritizes freed_thumbs over cloud_thumbs and network`() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        val freedDir = Files.createTempDirectory("freed-thumbs-prio").toFile()
        val freedStore = FreedThumbStore(freedDir)
        var networkHits = 0
        val api = DriveApiClient(
            client = OkHttpClient.Builder().addInterceptor { chain ->
                networkHits++
                val req = chain.request()
                if (req.url.host == "lh3.googleusercontent.com") {
                    Response.Builder().request(req).protocol(Protocol.HTTP_1_1)
                        .code(200).message("OK")
                        .header("Content-Type", "image/jpeg")
                        .body(byteArrayOf(5, 5, 5).toResponseBody())
                        .build()
                } else {
                    Response.Builder().request(req).protocol(Protocol.HTTP_1_1)
                        .code(200).message("OK")
                        .body("""{"thumbnailLink":"https://lh3.googleusercontent.com/t"}""".toResponseBody())
                        .build()
                }
            }.build(),
        )
        try {
            DriveUploadStore(context).use { db ->
                val thumbs = DriveCloudThumbnails(
                    context = context,
                    store = db,
                    api = api,
                    tokens = dummyToken,
                    network = object : NetworkCapabilityChecker {
                        override fun isDefaultNetworkValidated() = true
                    },
                    account = { "acc1" },
                    wifiOnly = { false },
                    freedThumbs = freedStore,
                )

                // 1. No freed, no cache -> hits network
                val (netBytes, netSource) = thumbs.loadWithSource("xhs:p1#1:main", "drv_1")
                assertArrayEquals(byteArrayOf(5, 5, 5), netBytes)
                assertEquals("network", netSource)
                assertTrue(networkHits > 0)

                // 2. Subsequent call without freed -> hits cloud_cache
                val hitsBeforeCache = networkHits
                val (cacheBytes, cacheSource) = thumbs.loadWithSource("xhs:p1#1:main", "drv_1")
                assertArrayEquals(byteArrayOf(5, 5, 5), cacheBytes)
                assertEquals("cloud_cache", cacheSource)
                assertEquals(hitsBeforeCache, networkHits)

                // 3. When freed_thumbs has the asset -> prioritizes freed over cloud_cache
                assertTrue(freedStore.writeBytes("xhs:p1#1:main", byteArrayOf(7, 7, 7)))
                val (freedBytes, freedSource) = thumbs.loadWithSource("xhs:p1#1:main", "drv_1")
                assertArrayEquals(byteArrayOf(7, 7, 7), freedBytes)
                assertEquals("freed", freedSource)
                assertEquals(hitsBeforeCache, networkHits)

                // 4. Placeholder when missing everywhere and offline
                val offlineThumbs = DriveCloudThumbnails(
                    context = context,
                    store = db,
                    api = api,
                    tokens = dummyToken,
                    network = object : NetworkCapabilityChecker {
                        override fun isDefaultNetworkValidated() = false
                    },
                    account = { null },
                    wifiOnly = { false },
                    freedThumbs = freedStore,
                )
                val (missingBytes, missingSource) = offlineThumbs.loadWithSource("xhs:none#1:main", "drv_none")
                assertNull(missingBytes)
                assertEquals("placeholder", missingSource)
            }
        } finally {
            freedDir.deleteRecursively()
        }
    }

    @Test
    fun `two-tier LRU evicts restored files before still-freed cloudOnly files`() = runBlocking {
        val dir = Files.createTempDirectory("freed-thumbs-2tier").toFile()
        try {
            var clock = 1_700_000_000_000L
            val cloudOnlyIds = setOf("xhs:still_freed#1:main")
            val store = FreedThumbStore(
                directory = dir,
                maxBytes = 6L,
                clock = { clock.also { clock += 2_000L } },
                cloudOnlyHashesProvider = {
                    cloudOnlyIds.map { FreedThumbStore.sha256(it) }.toSet()
                },
            )
            // Write "still_freed" first (oldest lastModified!)
            assertTrue(store.writeBytes("xhs:still_freed#1:main", byteArrayOf(1, 2, 3)))
            // Write "restored" later (newer lastModified!)
            assertTrue(store.writeBytes("xhs:restored#1:main", byteArrayOf(4, 5, 6)))
            // Adding a 3rd entry (total 9 > 6) must evict "restored" in Tier 1 even though
            // "still_freed" is older!
            assertTrue(store.writeBytes("xhs:restored2#1:main", byteArrayOf(7, 8, 9)))

            assertTrue(store.exists("xhs:still_freed#1:main"))
            assertFalse(store.exists("xhs:restored#1:main"))
            assertTrue(store.exists("xhs:restored2#1:main"))
        } finally {
            dir.deleteRecursively()
        }
    }
}
