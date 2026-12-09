package com.james.easysave.drive

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * build 111 unit tests for the Drive -> local history catalog: the pure
 * files_json matcher rules and the lookup semantics (facts vs postKnown).
 * The SQLite source itself needs a device and is covered by the build 110/111
 * field logs; everything here runs against an in-memory source.
 */
class DriveHistoryCatalogTest {

    private class FakeSource(private val records: Map<String, List<HistoryCatalogRecord>>) : HistoryCatalogSource {
        override fun recordsFor(postId: String): List<HistoryCatalogRecord> = records[postId].orEmpty()
        override fun close() {}
    }

    private fun rowJson(
        itemIndex: Int,
        mediaId: String,
        isImage: Boolean = true,
        status: String = "found",
        size: Long = 100L,
        md5: String = "md5_row",
        filename: String = "f_$mediaId",
        savedAt: Long = 1_700_000_000_000L,
    ): String = """{"item_index":$itemIndex,"media_id":"$mediaId","is_image":${if (isImage) 1 else 0},""" +
        """"status":"$status","size":$size,"md5":"$md5","filename":"$filename","saved_at":$savedAt}"""

    private fun files(vararg rows: String): String = rows.joinToString(",", prefix = "[", postfix = "]")

    private fun catalog(
        records: Map<String, List<HistoryCatalogRecord>>,
        sidecarResolver: ((String, Long) -> LocalMediaFacts?)? = null,
    ): DriveHistoryCatalog = DriveHistoryCatalog(
        sourceFactory = { FakeSource(records) },
        sidecarResolver = sidecarResolver,
    )

    // ---- HistoryCatalogMatcher ----

    @Test
    fun `matchRow prefers the still image for main and the motion row for live_video`() {
        val json = files(
            rowJson(1, "101", isImage = false, filename = "v1.mp4"),
            rowJson(1, "100", isImage = true, filename = "i1.jpg"),
        )
        val main = HistoryCatalogMatcher.matchRow(json, 1, "main")!!
        assertEquals("100", main.mediaId)
        assertEquals("i1.jpg", main.fileName)
        assertTrue(main.isImage)
        val live = HistoryCatalogMatcher.matchRow(json, 1, "live_video")!!
        assertEquals("101", live.mediaId)
        assertEquals("v1.mp4", live.fileName)
        assertFalse(live.isImage)
    }

    @Test
    fun `matchRow only accepts album-confirmed rows with a media id`() {
        val json = files(
            rowJson(1, "100", status = "unknown"),
            rowJson(1, ""),
            rowJson(2, "102"),
            rowJson(1, "103"),
        )
        val row = HistoryCatalogMatcher.matchRow(json, 1, "main")!!
        assertEquals("103", row.mediaId)
        // No row for item 3 at all.
        assertNull(HistoryCatalogMatcher.matchRow(json, 3, "main"))
        // Broken / empty json never throws.
        assertNull(HistoryCatalogMatcher.matchRow(null, 1, "main"))
        assertNull(HistoryCatalogMatcher.matchRow("not json", 1, "main"))
    }

    @Test
    fun `matchRow falls back to the motion row for a video-only post`() {
        val json = files(rowJson(1, "201", isImage = false, filename = "v.mp4", size = 50L))
        val row = HistoryCatalogMatcher.matchRow(json, 1, "main")!!
        assertEquals("201", row.mediaId)
        assertEquals(50L, row.size)
        assertFalse(row.isImage)
    }

    // ---- DriveHistoryCatalog.lookup ----

    @Test
    fun `lookup returns facts for a known item and keeps postKnown only for unknown items`() {
        val cat = catalog(
            mapOf(
                "p1" to listOf(HistoryCatalogRecord("xhs", files(rowJson(1, "100")))),
            ),
        )
        val hit = cat.lookup("xhs", "p1", 1, "main")
        assertEquals("100", hit.facts?.mediaId)
        assertTrue(hit.postKnown)

        val wrongItem = cat.lookup("xhs", "p1", 2, "main")
        assertNull(wrongItem.facts)
        assertTrue(wrongItem.postKnown)

        val unknownPost = cat.lookup("xhs", "p9", 1, "main")
        assertNull(unknownPost.facts)
        assertFalse(unknownPost.postKnown)
    }

    @Test
    fun `lookup resolves live_video against the motion row`() {
        val cat = catalog(
            mapOf(
                "p1" to listOf(
                    HistoryCatalogRecord(
                        "xhs",
                        files(
                            rowJson(1, "100", isImage = true, md5 = "md5_i"),
                            rowJson(1, "101", isImage = false, md5 = "md5_v", filename = "v.mp4"),
                        ),
                    ),
                ),
            ),
        )
        val live = cat.lookup("xhs", "p1", 1, "live_video").facts!!
        assertEquals("101", live.mediaId)
        assertEquals("md5_v", live.md5)
        assertEquals("video/mp4", live.mimeType)
        val main = cat.lookup("xhs", "p1", 1, "main").facts!!
        assertEquals("100", main.mediaId)
        assertEquals("image/jpeg", main.mimeType)
    }

    @Test
    fun `lookup resolves xmp through the sidecar resolver`() {
        val cat = catalog(
            mapOf("p1" to listOf(HistoryCatalogRecord("xhs", files(rowJson(1, "100"))))),
            sidecarResolver = { mainMediaId, savedAt ->
                LocalMediaFacts(
                    mediaId = "side_$mainMediaId",
                    size = 5L,
                    md5 = null,
                    fileName = "i1.jpg.xmp",
                    mimeType = "application/rdf+xml",
                    downloadedAt = savedAt,
                )
            },
        )
        val facts = cat.lookup("xhs", "p1", 1, "xmp").facts!!
        assertEquals("side_100", facts.mediaId)
        assertEquals("i1.jpg.xmp", facts.fileName)
        assertEquals("application/rdf+xml", facts.mimeType)
        assertEquals(1_700_000_000_000L, facts.downloadedAt)
    }

    @Test
    fun `lookup xmp without a sidecar resolver reports the item as missing`() {
        val cat = catalog(mapOf("p1" to listOf(HistoryCatalogRecord("xhs", files(rowJson(1, "100"))))))
        val miss = cat.lookup("xhs", "p1", 1, "xmp")
        assertNull(miss.facts)
        assertTrue(miss.postKnown)
    }

    @Test
    fun `lookup accepts a single record for the post even when the platform spelling differs`() {
        // Post ids are unique: one catalog record answers regardless of the
        // platform the Drive asset claims.
        val cat = catalog(mapOf("p1" to listOf(HistoryCatalogRecord("xhs", files(rowJson(1, "100"))))))
        val facts = cat.lookup("dy", "p1", 1, "main").facts
        assertEquals("100", facts?.mediaId)
    }

    @Test
    fun `lookup with ambiguous multi-platform records stays known but unmatched`() {
        val cat = catalog(
            mapOf(
                "p1" to listOf(
                    HistoryCatalogRecord("xhs", files(rowJson(1, "100"))),
                    HistoryCatalogRecord("dy", files(rowJson(1, "200"))),
                ),
            ),
        )
        val miss = cat.lookup("wb", "p1", 1, "main")
        assertNull(miss.facts)
        assertTrue(miss.postKnown)
    }

    @Test
    fun `lookup survives a source factory failure`() {
        val cat = DriveHistoryCatalog(sourceFactory = { throw IllegalStateException("no db") })
        val miss = cat.lookup("xhs", "p1", 1, "main")
        assertNull(miss.facts)
        assertFalse(miss.postKnown)
    }

    @Test
    fun `matches cloudOnly row with empty mediaId via assetId and driveFileId`() {
        val cloudRow = """{"item_index":1,"media_id":"","status":"cloudOnly","is_image":1,"size":54321,"md5":"deadbeef","filename":"freed.jpg","saved_at":1700000000,"asset_id":"xhs:p1#1:main","drive_file_id":"drv_123","mime_type":"image/webp"}"""
        val cat = catalog(
            mapOf("p1" to listOf(HistoryCatalogRecord("xhs", files(cloudRow)))),
        )
        val hit = cat.lookup("xhs", "p1", 1, "main")
        assertTrue(hit.facts != null)
        assertTrue(hit.postKnown)
        assertEquals("", hit.facts?.mediaId)
        assertEquals(54321L, hit.facts?.size)
        assertEquals("deadbeef", hit.facts?.md5)
        assertEquals("freed.jpg", hit.facts?.fileName)
        assertEquals("image/webp", hit.facts?.mimeType)
    }

    @Test
    fun `prefers found row over cloudOnly row when both exist`() {
        val cloudRow = """{"item_index":1,"media_id":"","status":"cloudOnly","is_image":1,"size":100,"drive_file_id":"drv_old"}"""
        val foundRow = rowJson(1, "999", isImage = true, size = 200L)
        val cat = catalog(
            mapOf("p1" to listOf(HistoryCatalogRecord("xhs", files(cloudRow, foundRow)))),
        )
        val hit = cat.lookup("xhs", "p1", 1, "main")
        assertEquals("999", hit.facts?.mediaId)
        assertEquals(200L, hit.facts?.size)
    }
}
