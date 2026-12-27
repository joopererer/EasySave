package com.james.easysave.provenance

import com.james.easysave.drive.DriveUploadSource
import com.james.easysave.drive.SourceSeekableInput
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest

/** A file is recognised as its backup once the information of this app is left out. */
class AddedProvenance212Test {
    private val root = listOf("../../../spec", "../../spec", "../spec", "spec", "../../../../spec")
        .map { File(it, "fixtures/provenance_golden") }.first { it.exists() }

    /** Files that had XMP of their own before. */
    private val hadXmp = setOf("jpeg_2_baidupan", "jpeg_3_exif_before_xmp", "mp4_2_xmp_uuid", "png_1_ig_item2", "webp_1_x_single")

    private val record = ProvenanceRecord(
        assetId = "01960000-0000-7000-8000-000000000212", capturedAt = "2026-12-27T00:00:00Z",
        capturedBy = "EasySave/1.20.0", metadataDate = "2026-12-27T00:00:00Z",
        sourceUrl = "https://www.xiaohongshu.com/explore/p1", platform = "xhs", sourceId = "p1",
        itemIndex = 1, itemCount = 2, pairId = "p1#1", title = "Title & <more>",
        creator = listOf("Alice"), description = "Caption", credit = "Alice",
        aiLabel = "label", aiLabelSource = "platform",
    )

    private fun md5(bytes: ByteArray) =
        MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun embed(input: ByteArray, extension: String, record: ProvenanceRecord = this.record): ByteArray {
        val file = File.createTempFile("added212", ".$extension")
        try {
            file.writeBytes(input)
            return ByteArrayOutputStream().also { ProvenanceEmbedder.embedToStream(file, it, record) }.toByteArray()
        } finally {
            file.delete()
        }
    }

    private fun same(written: ByteArray, original: ByteArray, md5: String = md5(original)) =
        AddedProvenance.matches(ByteArraySeekableInput(written), md5, original.size.toLong())

    private fun samples() = root.listFiles()!!.filter { it.isDirectory }.sortedBy { it.name }
        .map { dir -> dir to dir.listFiles()!!.first { it.name.startsWith("input.") } }

    @Test
    fun everyContainerIsRecognised_exceptFilesThatHadXmp() {
        for ((dir, input) in samples()) {
            val original = input.readBytes()
            val written = embed(original, input.extension)
            assertEquals(dir.name, dir.name !in hadXmp, same(written, original))
            assertFalse("${dir.name}: other content", same(written, original, "0".repeat(32)))
            assertFalse("${dir.name}: other size", AddedProvenance.matches(
                ByteArraySeekableInput(written), md5(original), original.size - 1L,
            ))
            assertFalse("${dir.name}: nothing was added", same(original, original))
        }
    }

    /** The golden outputs are byte for byte what the writer used for old files makes. */
    @Test
    fun outputOfTheDartWriterIsRecognised() {
        var checked = 0
        for ((dir, input) in samples()) {
            if (dir.name in hadXmp || JSONObject(File(dir, "provenance.json").readText()).has("subject")) continue
            val written = dir.listFiles()!!.first { it.name.startsWith("golden_output.") }.readBytes()
            assertTrue(dir.name, same(written, input.readBytes()))
            checked++
        }
        assertEquals(4, checked)
    }

    @Test
    fun aLastBoxOfOpenSizeIsRebuilt() {
        fun box(type: String, size: Int, body: ByteArray) =
            byteArrayOf(0, 0, 0, size.toByte()) + type.toByteArray() + body
        val original = box("ftyp", 20, "isom".toByteArray() + ByteArray(8)) + box("mdat", 0, ByteArray(40) { 7 })
        val written = embed(original, "mp4")
        assertTrue(written.size > original.size)
        assertTrue(same(written, original))
    }

    @Test
    fun anythingNotFromThisAppIsRefused() {
        val input = samples().first { it.first.name == "jpeg_1_no_metadata" }.second
        val original = input.readBytes()
        for (other in listOf(
            record.copy(capturedBy = "Other/1.0"),
            record.copy(subject = listOf("mine")),
            record.copy(rating = 5),
        )) {
            assertFalse(same(embed(original, "jpg", other), original))
        }
        // The picture changed as well.
        val written = embed(original, "jpg")
        written[written.size - 3] = (written[written.size - 3] + 1).toByte()
        assertFalse(same(written, original))
        assertFalse(same(ByteArray(500) { 3 }, ByteArray(400) { 3 }))
    }

    @Test
    fun aStreamCanBeReadInAnyOrder() {
        val bytes = ByteArray(100_000) { (it * 31).toByte() }
        var opened = 0
        val source = object : DriveUploadSource {
            override val totalSize = bytes.size.toLong()
            override fun openInputStream(offset: Long) = ByteArrayInputStream(bytes, offset.toInt(), bytes.size).also { opened++ }
        }
        SourceSeekableInput(source, bytes.size.toLong()).use { input ->
            for (at in listOf(0, 10, 99_990, 5)) {
                val out = ByteArray(10)
                input.seek(at.toLong())
                input.readFully(out)
                assertArrayEquals(bytes.copyOfRange(at, at + 10), out)
            }
        }
        assertEquals("only going back opens it again", 2, opened)
    }
}
