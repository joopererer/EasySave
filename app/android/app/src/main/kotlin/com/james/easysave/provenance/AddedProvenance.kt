package com.james.easysave.provenance

import java.security.MessageDigest

/**
 * Tells whether a file is another one plus the source information this app
 * writes. The information is left out while reading; no file is changed.
 *
 * Only a package that holds nothing but fields of this app is left out. If the
 * file had XMP before, its bytes cannot be rebuilt and the answer is no.
 */
object AddedProvenance {
    private const val APP = "EasySave/"

    /** Every field the app may write. Rating and subject belong to the user. */
    private val OWN = listOf(
        XmpFields.SCHEMA, XmpFields.ASSET_ID, XmpFields.CAPTURED_AT, XmpFields.CAPTURED_BY,
        XmpFields.METADATA_DATE, XmpFields.SOURCE_URL, XmpFields.PLATFORM, XmpFields.SOURCE_ID,
        XmpFields.ITEM_INDEX, XmpFields.ITEM_COUNT, XmpFields.AUTHOR_ID, XmpFields.PUBLISHED_AT,
        XmpFields.PAIR_ID, XmpFields.TITLE, XmpFields.CREATOR, XmpFields.DESCRIPTION,
        XmpFields.CREDIT, XmpFields.AI_LABEL, XmpFields.AI_LABEL_SOURCE,
        XmpFields.DIGITAL_SOURCE_TYPE, XmpFields.DC_SOURCE,
    ).map { it.namespaceUri to it.localName }.toSet()

    private class Cut(val start: Long, val stop: Long, val bytes: ByteArray = ByteArray(0))

    /** Whether [input] without the information of this app has this [size] and [md5]. */
    fun matches(input: SeekableInput, md5: String, size: Long): Boolean {
        // Writing the information only ever adds bytes.
        if (size <= 0 || md5.isBlank() || input.length <= size) return false
        return try {
            val xml = ProvenanceReader.readXmpXml(input)
            if (xml == null || !isOwn(xml)) return false
            originals(input).any { cuts ->
                input.length - cuts.sumOf { it.stop - it.start - it.bytes.size } == size &&
                    md5Without(input, cuts).equals(md5, ignoreCase = true)
            }
        } catch (_: Exception) {
            false
        }
    }

    internal fun isOwn(xml: String): Boolean = try {
        val pkg = XmpPackage.parse(xml)
        val description = pkg.descriptions.singleOrNull()
        val rdf = description?.parent
        val meta = rdf?.parent
        description != null &&
            pkg.getField(XmpFields.CAPTURED_BY)?.startsWith(APP) == true &&
            rdf?.localName == "RDF" && rdf.children.size == 1 && meta?.localName == "xmpmeta" &&
            meta.children.size == 1 && (meta.attributes + rdf.attributes).all { it.isNamespaceDeclaration } &&
            description.attributes.all {
                it.isNamespaceDeclaration || (it.namespaceUri to it.localName) in OWN ||
                    it.namespaceUri == XmpPackage.RDF_NS_URI && it.localName == "about"
            } &&
            description.children.all { (it.namespaceUri to it.localName) in OWN }
    } catch (_: Exception) {
        false
    }

    /** What the file may have been before: the writers do not tell which case it was. */
    private fun originals(input: SeekableInput): List<List<Cut>> = when (ProvenanceEmbedder.detectFormat(input)) {
        ProvenanceEmbedder.MediaFormat.JPEG -> {
            val header = JpegProvenanceWriter.XMP_APP1_HEADER
            JpegProvenanceWriter.scanSegments(input).firstOrNull {
                it.marker == 0xE1 && it.payloadStop - it.payloadStart >= header.size &&
                    bytes(input, it.payloadStart, header.size).contentEquals(header)
            }?.let { listOf(listOf(Cut(it.start, it.stop))) }.orEmpty()
        }
        ProvenanceEmbedder.MediaFormat.PNG -> {
            val keyword = (PngProvenanceWriter.PNG_XMP_KEYWORD + "\u0000").toByteArray()
            PngProvenanceWriter.scanChunks(input).firstOrNull {
                it.type == "iTXt" && it.dataStop - it.dataStart >= keyword.size &&
                    bytes(input, it.dataStart, keyword.size).contentEquals(keyword)
            }?.let { listOf(listOf(Cut(it.start, it.stop))) }.orEmpty()
        }
        ProvenanceEmbedder.MediaFormat.WEBP -> webp(input)
        ProvenanceEmbedder.MediaFormat.MP4 -> mp4(input)
        ProvenanceEmbedder.MediaFormat.UNSUPPORTED -> emptyList()
    }

    private fun webp(input: SeekableInput): List<List<Cut>> {
        val chunks = WebpProvenanceWriter.scanChunks(input)
        val xmp = chunks.firstOrNull { it.fourCc == WebpProvenanceWriter.WEBP_XMP_FOURCC } ?: return emptyList()
        val head = chunks.firstOrNull { it.fourCc == "VP8X" } ?: return emptyList()
        val flags = bytes(input, head.dataStart, 1)[0].toInt()
        val cut = Cut(xmp.start, xmp.stop)
        val cleared = Cut(head.dataStart, head.dataStart + 1, byteArrayOf((flags and WebpProvenanceWriter.WEBP_XMP_FLAG.inv()).toByte()))
        // The header was there before, or it was added for the flag alone.
        return listOf(listOf(cut, cleared), listOf(cut, Cut(head.start, head.stop))).map { cuts ->
            val length = input.length - cuts.sumOf { it.stop - it.start - it.bytes.size } - 8
            cuts + Cut(4, 8, ByteArray(4) { (length shr (8 * it)).toByte() })
        }
    }

    private fun mp4(input: SeekableInput): List<List<Cut>> {
        val boxes = Mp4ProvenanceWriter.scanBoxes(input)
        val xmp = boxes.lastOrNull()?.takeIf { it.isXmp && it.stop == input.length } ?: return emptyList()
        val cut = Cut(xmp.start, xmp.stop)
        val before = boxes.getOrNull(boxes.size - 2)?.takeIf { it.headerSize == 8 }
        // A last box of size 0 got its real size when the information was added.
        return listOfNotNull(listOf(cut), before?.let { listOf(cut, Cut(it.start, it.start + 4, ByteArray(4))) })
    }

    private fun bytes(input: SeekableInput, at: Long, count: Int) = ByteArray(count).also {
        input.seek(at)
        input.readFully(it)
    }

    private fun md5Without(input: SeekableInput, cuts: List<Cut>): String {
        val digest = MessageDigest.getInstance("MD5")
        val buffer = ByteArray(256 * 1024)
        var position = 0L
        fun copyTo(stop: Long) {
            input.seek(position)
            while (position < stop) {
                val n = input.read(buffer, 0, minOf(buffer.size.toLong(), stop - position).toInt())
                if (n <= 0) throw java.io.EOFException()
                digest.update(buffer, 0, n)
                position += n
            }
        }
        for (cut in cuts.sortedBy { it.start }) {
            copyTo(cut.start)
            digest.update(cut.bytes)
            position = cut.stop
        }
        copyTo(input.length)
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}
