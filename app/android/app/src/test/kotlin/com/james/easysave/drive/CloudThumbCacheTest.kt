package com.james.easysave.drive

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.nio.file.Files

class CloudThumbCacheTest {
    @Test
    fun `preview reaches link fallback and later serves cache without a network`() = runBlocking {
        val directory = Files.createTempDirectory("cloud-thumbs").toFile()
        try {
            val cache = CloudThumbCache(directory)
            val expected = byteArrayOf(1, 2, 3)
            val calls = mutableListOf<String>()
            val (fresh, source) = cache.load("asset", { true }, {
                calls.add("file")
                null
            }, {
                calls.add("link")
                expected
            })
            assertEquals(listOf("file", "link"), calls)
            assertEquals("thumbnail_link", source)
            assertArrayEquals(expected, fresh)
            val (cached, cachedSource) = cache.load("asset", { false }, { error("network") }, { error("network") })
            assertEquals("cache", cachedSource)
            assertArrayEquals(expected, cached)
            val (empty, missingSource) = cache.load("other", { false }, { error("network") }, { error("network") })
            assertNull(empty)
            assertEquals("placeholder", missingSource)
            assertEquals("placeholder", cache.load("expired", { true }, { null }, { null }).second)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `disk cache evicts least recently accessed preview`() = runBlocking {
        val directory = Files.createTempDirectory("cloud-thumbs").toFile()
        try {
            var clock = System.currentTimeMillis()
            val cache = CloudThumbCache(directory, maxBytes = 6, clock = { clock.also { clock += 2_000 } })
            for (id in listOf("a", "b", "a", "c")) {
                cache.load(id, { true }, { byteArrayOf(1, 2, 3) }, { error("link") })
            }
            assertEquals("cache", cache.load("a", { false }, { null }, { null }).second)
            assertEquals("placeholder", cache.load("b", { false }, { null }, { null }).second)
            assertEquals("cache", cache.load("c", { false }, { null }, { null }).second)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `portrait and landscape output have a 420 pixel long edge`() {
        assertEquals(420 to 236, DriveCloudThumbnails.dimensions(1920, 1080))
        assertEquals(236 to 420, DriveCloudThumbnails.dimensions(1080, 1920))
    }
}
