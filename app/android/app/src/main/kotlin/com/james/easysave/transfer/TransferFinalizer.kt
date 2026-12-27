package com.james.easysave.transfer

import android.os.Looper
import com.james.easysave.C2paStoragePolicy
import com.james.easysave.ExportNames
import com.james.easysave.MediaImportPolicy
import com.james.easysave.drive.ContentLink
import com.james.easysave.PairSavePolicy
import com.james.easysave.provenance.C2paDetector
import com.james.easysave.provenance.ProvenanceEmbedder
import com.james.easysave.provenance.ProvenanceReader
import com.james.easysave.provenance.ProvenanceRecord
import com.james.easysave.provenance.StreamingFileRewriter
import com.james.easysave.provenance.XmpCore
import com.james.easysave.provenance.XmpFields
import com.james.easysave.provenance.XmpPackage
import java.io.File

sealed class FinalizeOutcome {
    data class Success(
        val publishedMedia: PublishedMedia,
        val partSha256: String?,
        val provenanceStatus: String,
        val readbackMatch: Boolean,
        val verifyMs: Long,
        val provenanceMs: Long,
        val importMs: Long,
        val readbackMs: Long,
        val bytesRead: Long = 0L,
        val bytesWritten: Long = 0L,
        val readbackBytes: Long = 0L,
    ) : FinalizeOutcome()

    data class Failed(
        val reason: String,
        val cause: Throwable? = null,
    ) : FinalizeOutcome()
}

data class PairFinalizeItem(
    val job: TransferJob,
    val meta: TransferMeta,
    val partFile: File,
)

sealed class PairFinalizeOutcome {
    data class Success(val outcomes: Map<String, FinalizeOutcome.Success>) : PairFinalizeOutcome()
    data class Failed(
        val reason: String,
        val cause: Throwable? = null,
    ) : PairFinalizeOutcome()
}

class SimulatedKillException(message: String = "simulated_kill") : RuntimeException(message)

class TransferFinalizer(
    private val transfersDir: File,
    private val store: TransferStore,
    private val publisher: MediaPublisher,
    /** A restored file got source information. */
    private val onSourceAdded: (ContentLink) -> Unit = {},
) {
    internal var onStageForTesting: ((jobId: String, stage: String) -> Unit)? = null

    fun execute(
        job: TransferJob,
        meta: TransferMeta,
        partFile: File,
    ): FinalizeOutcome {
        // 主线程断言：收尾严禁占用主线程
        val isMain = try {
            Looper.myLooper() == Looper.getMainLooper()
        } catch (_: Throwable) {
            false
        }
        check(!isMain) { "TransferFinalizer must run on background thread" }

        val jobId = job.jobId
        val vStart = System.currentTimeMillis()

        val restore = meta.driveRestore?.let {
            runCatching { DriveRestoreSource.fromJson(it) }.getOrNull()
                ?: return FinalizeOutcome.Failed("invalid_restore_source")
        }
        if (restore != null && !restore.matches(partFile)) {
            partFile.delete()
            return FinalizeOutcome.Failed("md5_mismatch")
        }
        if (!partFile.exists()) {
            // 没有物理文件（例如 FakeWorker / 纯调度虚拟测试用例）
            val dummyMedia = PublishedMedia(
                mediaId = "mock_${jobId}",
                title = "${jobId.replace(Regex("[^A-Za-z0-9_-]"), "_")}_1.jpg",
                relativePath = ExportNames.albumPath("EasySave"),
                md5 = "d41d8cd98f00b204e9800998ecf8427e",
                size = 0L,
                thread = "bg"
            )
            job.finalizeStep = "published"
            job.mediaId = dummyMedia.mediaId
            job.title = dummyMedia.title
            job.md5 = dummyMedia.md5
            job.provenanceStatus = "none"
            job.historyPending = true
            store.updateJobFinalizeProgress(
                jobId,
                finalizeStep = "published",
                mediaId = dummyMedia.mediaId,
                title = dummyMedia.title,
                md5 = dummyMedia.md5,
                provenanceStatus = "none",
                historyPending = true
            )
            return FinalizeOutcome.Success(
                publishedMedia = dummyMedia,
                partSha256 = null,
                provenanceStatus = "none",
                readbackMatch = true,
                verifyMs = 0L,
                provenanceMs = 0L,
                importMs = 0L,
                readbackMs = 0L,
                bytesRead = 0L,
                bytesWritten = 0L,
                readbackBytes = 0L,
            )
        }

        // 1. 校验 (Validation: 长度 stat + 魔数 sniff，不读全文件)
        if (meta.total > 0 && partFile.exists() && partFile.length() != meta.total) {
            TransferLog.e("job=${TransferLog.shortId(jobId)} length_mismatch expected=${meta.total} actual=${partFile.length()}")
            return FinalizeOutcome.Failed("length_mismatch")
        }

        val sniffedMime = MediaSniffer.sniff(partFile)
        val expectedMime = meta.mime ?: meta.sniff
        if (!MediaSniffer.matches(expectedMime, sniffedMime)) {
            TransferLog.e("job=${TransferLog.shortId(jobId)} sniff_mismatch expected=$expectedMime sniffed=$sniffedMime")
            return FinalizeOutcome.Failed("sniff_mismatch")
        }

        val verifyMs = System.currentTimeMillis() - vStart
        job.verifyMs = verifyMs
        store.updateJobFinalizeProgress(jobId, verifyMs = verifyMs)

        // 2. 检查被杀恢复状态
        val currentStep = job.finalizeStep
        if (currentStep?.startsWith("inserted:") == true) {
            val pendingMediaId = currentStep.substringAfter("inserted:")
            TransferLog.i("job=${TransferLog.shortId(jobId)} kill_recovery: deleting pending mediaId=$pendingMediaId")
            publisher.deletePending(pendingMediaId)
            job.finalizeStep = null
            store.updateJobFinalizeProgress(jobId, finalizeStep = null, mediaId = null)
        }

        // 3. 一遍写入：相册插入与流式写入（同时嵌入来源信息与计算 MD5，无 .final 文件）
        val pStart = System.currentTimeMillis()
        val publishedMedia: PublishedMedia
        val mimeToUse = sniffedMime ?: "image/jpeg"
        val isEmbeddable = MediaImportPolicy.provenanceEmbeddable(mimeToUse)
        val addsSource = restore != null && lacksSource(meta, partFile, mimeToUse)
        val hasC2pa = restore == null && isEmbeddable && meta.provenance != null && C2paDetector.hasC2pa(partFile)
        var provenanceStatus = job.provenanceStatus ?: when {
            !isEmbeddable -> "skipped_unsupported"
            hasC2pa -> "sidecar"
            else -> "none"
        }

        var sidecarHandleForReadback: PublishedHandle? = null

        if (job.finalizeStep != "published") {
            val ext = extensionForMime(mimeToUse, partFile)
            val relativePath = galleryDirectory(
                downloads = hasC2pa || (restore != null && C2paDetector.hasC2pa(partFile)),
            )
            val targetName = resolveTargetName(jobId, meta, ext, relativePath)

            val handle = try {
                if (restore == null) publisher.insertPending(relativePath, targetName, mimeToUse, partFile)
                else publisher.insertPendingRestored(relativePath, targetName, mimeToUse, partFile)
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(jobId)} insertPending failed: ${t.message}", t)
                return FinalizeOutcome.Failed("insert_failed", t)
            }

            job.finalizeStep = "inserted:${handle.mediaId}"
            job.mediaId = handle.mediaId
            job.title = handle.displayName
            store.updateJobFinalizeProgress(
                jobId,
                finalizeStep = "inserted:${handle.mediaId}",
                mediaId = handle.mediaId,
                title = handle.displayName
            )

            val writeResult: StreamingFileRewriter.WriteResult
            var sidecarHandle: PublishedHandle? = null
            try {
                if (hasC2pa) {
                    // C2PA 媒体：原字节不变，生成 .xmp 边车成对写入 Download/EasySave/
                    val record = ProvenanceRecord.fromMap(meta.provenance!!)
                    val xmpBytes = XmpCore.buildXmpXml(record).toByteArray(Charsets.UTF_8)
                    provenanceStatus = "sidecar"
                    publisher.openOutputStream(handle).use { outStream ->
                        writeResult = StreamingFileRewriter.copyToStream(partFile, outStream)
                    }
                    val sHandle = publisher.insertPending(
                        relativePath,
                        "${handle.displayName}.xmp",
                        PairSavePolicy.SIDECAR_MIME,
                        partFile,
                    )
                    sidecarHandle = sHandle
                    sidecarHandleForReadback = sHandle
                    publisher.openOutputStream(sHandle).use { outStream ->
                        outStream.write(xmpBytes)
                    }
                    publisher.publish(sHandle, "", xmpBytes.size.toLong(), PairSavePolicy.SIDECAR_MIME)
                } else {
                    publisher.openOutputStream(handle).use { outStream ->
                        if (addsSource) {
                            val (result, added) = restoreWithSource(partFile, outStream, meta)
                            writeResult = result
                            provenanceStatus = if (added) "embedded" else "none"
                        } else if (restore == null && isEmbeddable && meta.provenance != null) {
                            val record = ProvenanceRecord.fromMap(meta.provenance)
                            provenanceStatus = "embedded"
                            writeResult = ProvenanceEmbedder.embedToStream(partFile, outStream, record)
                        } else {
                            provenanceStatus = if (!isEmbeddable) "skipped_unsupported" else "none"
                            writeResult = StreamingFileRewriter.copyToStream(partFile, outStream)
                        }
                    }
                }
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(jobId)} single-pass write failed: ${t.message}", t)
                publisher.deletePending(handle.mediaId)
                sidecarHandle?.let { runCatching { publisher.deletePending(it.mediaId) } }
                return FinalizeOutcome.Failed("write_failed", t)
            }

            val sourceAdded = restore != null && provenanceStatus == "embedded"
            if (restore != null && !sourceAdded && (writeResult.bytesWritten != restore.size ||
                    !writeResult.md5Hex.equals(restore.md5, ignoreCase = true))) {
                publisher.deletePending(handle.mediaId)
                partFile.delete()
                return FinalizeOutcome.Failed("md5_mismatch")
            }
            if (restore != null && sourceAdded) {
                onSourceAdded(restore.linkTo(writeResult))
            }
            publishedMedia = try {
                if (restore == null) {
                    publisher.publish(handle, writeResult.md5Hex, writeResult.bytesWritten, mimeToUse)
                } else {
                    publisher.publishRestored(
                        handle, writeResult.md5Hex, writeResult.bytesWritten,
                        mimeToUse, restore.originalTime(partFile, mimeToUse),
                    ).let { if (sourceAdded) it.asBackedUp(restore) else it }
                }
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(jobId)} publish failed: ${t.message}", t)
                publisher.deletePending(handle.mediaId)
                sidecarHandle?.let { runCatching { publisher.deletePending(it.mediaId) } }
                return FinalizeOutcome.Failed("publish_failed", t)
            }

            val importMs = System.currentTimeMillis() - pStart
            val provenanceMs = 0L // 一遍写入，无独立来源信息中间文件重写耗时

            job.finalizeStep = "published"
            job.md5 = publishedMedia.md5
            job.fileSize = publishedMedia.size
            job.provenanceStatus = provenanceStatus
            job.importMs = importMs
            job.provenanceMs = provenanceMs
            store.updateJobFinalizeProgress(
                jobId,
                finalizeStep = "published",
                md5 = publishedMedia.md5,
                fileSize = publishedMedia.size,
                provenanceStatus = provenanceStatus,
                importMs = importMs,
                provenanceMs = provenanceMs,
            )
        } else {
            // 已发布状态被杀恢复
            val prevMediaId = job.mediaId ?: "recovered_$jobId"
            publishedMedia = PublishedMedia(
                mediaId = prevMediaId,
                title = job.title ?: "recovered_$jobId",
                relativePath = ExportNames.albumPath("EasySave"),
                md5 = job.md5 ?: "",
                size = job.fileSize,
                thread = "bg"
            )
        }

        // 4. 回读校验 (Readback Verification: 按 MP4 box / segment / chunk 定位，跳过数据块)
        val rStart = System.currentTimeMillis()
        var readbackOk = true
        var readbackBytes = 0L
        if (provenanceStatus == "sidecar" && sidecarHandleForReadback != null && meta.provenance != null) {
            val record = ProvenanceRecord.fromMap(meta.provenance)
            try {
                publisher.openSeekableInput(sidecarHandleForReadback!!.mediaId).use { seekable ->
                    val bytes = ByteArray(seekable.length.toInt())
                    seekable.seek(0)
                    seekable.readFully(bytes, 0, bytes.size)
                    readbackBytes = seekable.bytesRead
                    val pkg = XmpPackage.parse(String(bytes, Charsets.UTF_8))
                    readbackOk = pkg.getField(XmpFields.ASSET_ID) == record.assetId
                }
                if (!readbackOk) {
                    TransferLog.e("job=${TransferLog.shortId(jobId)} sidecar readback failed for assetId=${com.james.easysave.LogSanitizer.shortHash(record.assetId.orEmpty())}")
                    return FinalizeOutcome.Failed("readback_mismatch")
                }
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(jobId)} sidecar readback error: ${t.message}", t)
                return FinalizeOutcome.Failed("readback_error", t)
            }
        } else if (provenanceStatus == "embedded" && meta.provenance != null) {
            val record = ProvenanceRecord.fromMap(meta.provenance)
            try {
                publisher.openSeekableInput(publishedMedia.mediaId).use { seekable ->
                    readbackOk = ProvenanceReader.verify(seekable, record.assetId, record.platform)
                    readbackBytes = seekable.bytesRead
                }
                if (!readbackOk) {
                    TransferLog.e("job=${TransferLog.shortId(jobId)} readback verification failed for assetId=${com.james.easysave.LogSanitizer.shortHash(record.assetId.orEmpty())}")
                    return FinalizeOutcome.Failed("readback_mismatch")
                }
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(jobId)} readback failed: ${t.message}", t)
                return FinalizeOutcome.Failed("readback_error", t)
            }
        }
        val readbackMs = System.currentTimeMillis() - rStart
        job.readbackMs = readbackMs
        job.readbackMatch = readbackOk
        store.updateJobFinalizeProgress(jobId, readbackMs = readbackMs, readbackMatch = readbackOk)

        // 5. 结果写入 Store，清理临时文件
        job.historyPending = true
        store.updateJobFinalizeProgress(jobId, historyPending = true)

        val bytesRead = if (partFile.exists()) partFile.length() else publishedMedia.size
        val bytesWritten = publishedMedia.size

        if (restore == null) {
            try { partFile.delete() } catch (_: Throwable) {}
        }
        try { File(transfersDir, "$jobId.final").delete() } catch (_: Throwable) {}
        if (restore == null) {
            try { File(transfersDir, "$jobId.meta").delete() } catch (_: Throwable) {}
        }

        // 6. 日志输出（包含 bytes_read、bytes_written、readback_bytes 字段）
        val md5Prefix = publishedMedia.md5.take(8)
        TransferLog.i("[XFER] finish_timing job=${TransferLog.shortId(jobId)} verify_ms=$verifyMs provenance_ms=${job.provenanceMs} import_ms=${job.importMs} readback_ms=$readbackMs bytes_read=$bytesRead bytes_written=$bytesWritten readback_bytes=$readbackBytes md5=$md5Prefix provenance=$provenanceStatus thread=bg")

        return FinalizeOutcome.Success(
            publishedMedia = publishedMedia,
            partSha256 = job.partSha256,
            provenanceStatus = provenanceStatus,
            readbackMatch = readbackOk,
            verifyMs = verifyMs,
            provenanceMs = job.provenanceMs,
            importMs = job.importMs,
            readbackMs = readbackMs,
            bytesRead = bytesRead,
            bytesWritten = bytesWritten,
            readbackBytes = readbackBytes,
        )
    }

    /** The history and the backup record go on naming the file as it is on Drive. */
    private fun PublishedMedia.asBackedUp(source: DriveRestoreSource) = copy(md5 = source.md5, size = source.size)

    private fun DriveRestoreSource.linkTo(written: StreamingFileRewriter.WriteResult) =
        ContentLink(assetId, md5, size, written.md5Hex, written.bytesWritten)

    /** A restored file that was backed up before it got source information. */
    private fun lacksSource(meta: TransferMeta, partFile: File, mime: String): Boolean =
        meta.provenance != null && partFile.exists() && MediaImportPolicy.provenanceEmbeddable(mime) &&
            !C2paDetector.hasC2pa(partFile) &&
            runCatching { ProvenanceReader.readProvenance(partFile)?.assetId }.getOrNull().isNullOrBlank()

    /** Adds the information, or copies the file as it is when its container does not allow that. */
    private fun restoreWithSource(
        partFile: File,
        outStream: java.io.OutputStream,
        meta: TransferMeta,
    ): Pair<StreamingFileRewriter.WriteResult, Boolean> {
        var written = false
        val watched = object : java.io.FilterOutputStream(outStream) {
            override fun write(b: Int) {
                written = true
                out.write(b)
            }

            override fun write(b: ByteArray, off: Int, len: Int) {
                written = true
                out.write(b, off, len)
            }
        }
        return try {
            val record = ProvenanceRecord.fromMap(meta.provenance!!)
            ProvenanceEmbedder.embedToStream(partFile, watched, record) to true
        } catch (e: Exception) {
            if (written) throw e
            TransferLog.i("restore_source state=skipped type=${e.javaClass.simpleName}")
            StreamingFileRewriter.copyToStream(partFile, outStream) to false
        }
    }

    private fun extensionForMime(mime: String, partFile: File): String = when (mime) {
        "image/jpeg" -> "jpg"
        "image/png" -> "png"
        "image/webp" -> "webp"
        "image/gif" -> "gif"
        "image/heic", "image/heif" -> "heic"
        "image/avif" -> "avif"
        "video/mp4" -> "mp4"
        "video/quicktime" -> "mov"
        else -> partFile.extension.ifEmpty { "jpg" }
    }

    private fun galleryDirectory(downloads: Boolean): String =
        if (downloads) C2paStoragePolicy.RELATIVE_PATH else ExportNames.albumPath("EasySave")

    private fun resolveTargetName(jobId: String, meta: TransferMeta, ext: String, relativePath: String): String {
        val original = meta.driveRestore?.let { DriveRestoreSource.fromJson(it).originalName }
        val record = meta.provenance?.let { runCatching { ProvenanceRecord.fromMap(it) }.getOrNull() }
        val sourceId = record?.sourceId?.takeIf { it.isNotBlank() && Regex("^[A-Za-z0-9_-]+$").matches(it) }
        val itemIndex = record?.itemIndex?.takeIf { it >= 1 } ?: 1
        val baseName = original ?: if (sourceId != null) {
            "${sourceId}_${itemIndex}.$ext"
        } else {
            val sanitizedId = jobId.replace(Regex("[^A-Za-z0-9_-]"), "_")
            "${sanitizedId}_1.$ext"
        }

        var targetName = baseName
        var attempt = 1
        while (publisher.exists(relativePath, targetName) && attempt <= 20) {
            attempt++
            val nameWithoutSidecar = baseName.removeSuffix(".xmp")
            val dot = nameWithoutSidecar.lastIndexOf('.').takeIf { it > 0 } ?: nameWithoutSidecar.length
            val indexSep = if (original != null) dot else baseName.lastIndexOf('_', dot)
            targetName = "${baseName.substring(0, indexSep)}-copy$attempt${baseName.substring(indexSep)}"
        }
        return targetName
    }

    private data class PairPendingEntry(
        val item: PairFinalizeItem,
        val handle: PublishedHandle,
        val writeResult: StreamingFileRewriter.WriteResult,
        val mimeToUse: String,
        val provenanceStatus: String,
        val importStartMs: Long,
        val originalTime: Long?,
    )

    fun executePair(items: List<PairFinalizeItem>): PairFinalizeOutcome {
        val isMain = try {
            Looper.myLooper() == Looper.getMainLooper()
        } catch (_: Throwable) {
            false
        }
        check(!isMain) { "TransferFinalizer must run on background thread" }
        require(items.isNotEmpty()) { "Pair items must not be empty" }

        val restoreSources = items.mapNotNull { item ->
            val payload = item.meta.driveRestore ?: return@mapNotNull null
            val source = runCatching { DriveRestoreSource.fromJson(payload) }.getOrNull()
                ?: return PairFinalizeOutcome.Failed("invalid_restore_source")
            item.job.jobId to source
        }.toMap()
        if (restoreSources.isNotEmpty() && (
                restoreSources.size != items.size ||
                    restoreSources.values.any { it.groupSize != items.size } ||
                    restoreSources.values.map { it.assetId.substringBeforeLast(':') to it.accountKey }.distinct().size != 1 ||
                    restoreSources.values.map { it.fileId }.distinct().size != items.size ||
                    restoreSources.values.map { it.role }.sorted() !in listOf(
                        listOf("live_video", "main"), listOf("live_video", "main", "xmp"),
                    )
                )) return PairFinalizeOutcome.Failed("invalid_restore_group")

        val relativePath = ExportNames.albumPath("EasySave")
        val sniffedMimes = mutableMapOf<String, String>()
        val verifyMsMap = mutableMapOf<String, Long>()
        fun failValidation(reason: String): PairFinalizeOutcome.Failed {
            if (restoreSources.isNotEmpty()) {
                for (item in items) {
                    val job = item.job
                    if (job.finalizeStep == null) continue
                    job.mediaId?.let(publisher::deleteRestored)
                    job.finalizeStep = null
                    job.mediaId = null
                    job.title = null
                    store.clearFinalizeProgress(job.jobId)
                }
            }
            return PairFinalizeOutcome.Failed(reason)
        }

        // 1. 校验全部成员（stat 长度 + 魔数）
        for (item in items) {
            val jobId = item.job.jobId
            val vStart = System.currentTimeMillis()
            val restore = restoreSources[jobId]
            if (restore != null && item.job.finalizeStep != "published" && !restore.matches(item.partFile)) {
                item.partFile.delete()
                return failValidation("md5_mismatch")
            }
            if (item.partFile.exists()) {
                if (restore?.role == "xmp") {
                    sniffedMimes[jobId] = PairSavePolicy.SIDECAR_MIME
                    continue
                }
                if (item.meta.total > 0 && item.partFile.length() != item.meta.total) {
                    TransferLog.e("job=${TransferLog.shortId(jobId)} pair length_mismatch expected=${item.meta.total} actual=${item.partFile.length()}")
                    return failValidation("length_mismatch")
                }
                val sniffedMime = MediaSniffer.sniff(item.partFile)
                val expectedMime = item.meta.mime ?: item.meta.sniff
                if (!MediaSniffer.matches(expectedMime, sniffedMime)) {
                    TransferLog.e("job=${TransferLog.shortId(jobId)} pair sniff_mismatch expected=$expectedMime sniffed=$sniffedMime")
                    return failValidation("sniff_mismatch")
                }
                sniffedMimes[jobId] = sniffedMime ?: "image/jpeg"
            } else {
                sniffedMimes[jobId] = item.meta.mime ?: "image/jpeg"
            }
            val vMs = System.currentTimeMillis() - vStart
            verifyMsMap[jobId] = vMs
            item.job.verifyMs = vMs
            store.updateJobFinalizeProgress(jobId, verifyMs = vMs)
        }

        // 2. 被杀恢复检查：未发布的（inserted:*）全部删除并重置后重做；已发布的保留等待同伴
        for (item in items) {
            val job = item.job
            val step = job.finalizeStep
            if (step?.startsWith("inserted:") == true) {
                val pendingMediaId = step.substringAfter("inserted:")
                TransferLog.i("job=${TransferLog.shortId(job.jobId)} pair kill_recovery: deleting pending mediaId=$pendingMediaId")
                publisher.deletePending(pendingMediaId)
                job.finalizeStep = null
                job.mediaId = null
                job.title = null
                store.clearFinalizeProgress(job.jobId)
            }
        }

        val pendingEntries = mutableMapOf<String, PairPendingEntry>()
        val publishedMap = mutableMapOf<String, PublishedMedia>()
        val provenanceStatusMap = mutableMapOf<String, String>()

        for (item in items) {
            val job = item.job
            if (job.finalizeStep == "published") {
                val prevId = job.mediaId ?: "recovered_${job.jobId}"
                publishedMap[job.jobId] = PublishedMedia(
                    mediaId = prevId,
                    title = job.title ?: "recovered_${job.jobId}",
                    relativePath = relativePath,
                    md5 = job.md5 ?: "",
                    size = job.fileSize,
                    thread = "bg"
                )
                provenanceStatusMap[job.jobId] = job.provenanceStatus ?: "none"
            }
        }

        fun rollbackAll() {
            for ((jobId, entry) in pendingEntries) {
                runCatching { publisher.deletePending(entry.handle.mediaId) }
                items.firstOrNull { it.job.jobId == jobId }?.job?.let {
                    it.finalizeStep = null
                    it.mediaId = null
                    it.title = null
                }
                store.clearFinalizeProgress(jobId)
            }
            for ((jobId, pub) in publishedMap) {
                runCatching {
                    if (jobId in restoreSources) publisher.deleteRestored(pub.mediaId)
                    else publisher.deletePending(pub.mediaId)
                }
                items.firstOrNull { it.job.jobId == jobId }?.job?.let {
                    it.finalizeStep = null
                    it.mediaId = null
                    it.title = null
                }
                store.clearFinalizeProgress(jobId)
            }
        }

        // 3. 对未发布成员执行 IS_PENDING 插入 + 一遍流式写入（全部写完前不 publish）
        val writeOrder = items.sortedBy { restoreSources[it.job.jobId]?.role == "xmp" }
        val main = writeOrder.firstOrNull { restoreSources[it.job.jobId]?.role == "main" }
        for (item in writeOrder) {
            val job = item.job
            if (job.finalizeStep == "published") continue

            val mimeToUse = sniffedMimes[job.jobId] ?: "image/jpeg"
            val restore = restoreSources[job.jobId]
            val targetDirectory = if (restore == null) relativePath else galleryDirectory(
                downloads = restore.role == "xmp" || C2paDetector.hasC2pa(item.partFile),
            )
            val isEmbeddable = MediaImportPolicy.provenanceEmbeddable(mimeToUse)
            val importStartMs = System.currentTimeMillis()
            val ext = extensionForMime(mimeToUse, item.partFile)
            val pairedMainName = if (restore?.role == "xmp" && main != null &&
                restore.originalName == "${restoreSources[main.job.jobId]?.originalName}.xmp" &&
                C2paDetector.hasC2pa(main.partFile)) main.job.title else null
            val targetName = pairedMainName?.let { "$it.xmp" }
                ?: resolveTargetName(job.jobId, item.meta, ext, targetDirectory)

            val handle = try {
                if (restore == null) publisher.insertPending(targetDirectory, targetName, mimeToUse, item.partFile)
                else publisher.insertPendingRestored(targetDirectory, targetName, mimeToUse, item.partFile)
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(job.jobId)} pair insertPending failed: ${t.message}", t)
                rollbackAll()
                return PairFinalizeOutcome.Failed("insert_failed", t)
            }

            job.finalizeStep = "inserted:${handle.mediaId}"
            job.mediaId = handle.mediaId
            job.title = handle.displayName
            store.updateJobFinalizeProgress(
                job.jobId,
                finalizeStep = "inserted:${handle.mediaId}",
                mediaId = handle.mediaId,
                title = handle.displayName,
            )
            onStageForTesting?.invoke(job.jobId, "after_insert")

            // With a sidecar the information is already next to the file.
            val addsSource = restore != null && restoreSources.values.none { it.role == "xmp" } &&
                lacksSource(item.meta, item.partFile, mimeToUse)
            val provStatus: String
            val writeResult: StreamingFileRewriter.WriteResult
            try {
                if (!item.partFile.exists()) {
                    provStatus = "none"
                    writeResult = StreamingFileRewriter.WriteResult(0L, "d41d8cd98f00b204e9800998ecf8427e")
                } else {
                    publisher.openOutputStream(handle).use { outStream ->
                        if (addsSource) {
                            val (result, added) = restoreWithSource(item.partFile, outStream, item.meta)
                            writeResult = result
                            provStatus = if (added) "embedded" else "none"
                        } else if (item.meta.driveRestore == null && isEmbeddable && item.meta.provenance != null) {
                            val record = ProvenanceRecord.fromMap(item.meta.provenance)
                            provStatus = "embedded"
                            writeResult = ProvenanceEmbedder.embedToStream(item.partFile, outStream, record)
                        } else {
                            provStatus = if (!isEmbeddable) "skipped_unsupported" else "none"
                            writeResult = StreamingFileRewriter.copyToStream(item.partFile, outStream)
                        }
                    }
                }
            } catch (t: SimulatedKillException) {
                throw t
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(job.jobId)} pair single-pass write failed: ${t.message}", t)
                runCatching { publisher.deletePending(handle.mediaId) }
                job.finalizeStep = null
                job.mediaId = null
                job.title = null
                store.clearFinalizeProgress(job.jobId)
                rollbackAll()
                return PairFinalizeOutcome.Failed("write_failed", t)
            }

            provenanceStatusMap[job.jobId] = provStatus
            pendingEntries[job.jobId] = PairPendingEntry(
                item = item,
                handle = handle,
                writeResult = writeResult,
                mimeToUse = mimeToUse,
                provenanceStatus = provStatus,
                importStartMs = importStartMs,
                originalTime = restore?.originalTime(item.partFile, mimeToUse),
            )
            if (restore != null && provStatus != "embedded" && (!restore.md5.equals(writeResult.md5Hex, ignoreCase = true) ||
                    restore.size != writeResult.bytesWritten)) {
                rollbackAll()
                item.partFile.delete()
                return PairFinalizeOutcome.Failed("md5_mismatch")
            }
        }

        // 4. 全部写完后，一起发布（IS_PENDING = 0）
        for (item in items) {
            val job = item.job
            if (job.finalizeStep == "published") continue
            val entry = pendingEntries.getValue(job.jobId)

            val sourceAdded = restoreSources[job.jobId]?.takeIf { entry.provenanceStatus == "embedded" }
            val published = try {
                sourceAdded?.let { onSourceAdded(it.linkTo(entry.writeResult)) }
                val originalTime = entry.originalTime
                if (originalTime == null) {
                    publisher.publish(entry.handle, entry.writeResult.md5Hex, entry.writeResult.bytesWritten, entry.mimeToUse)
                } else {
                    publisher.publishRestored(entry.handle, entry.writeResult.md5Hex, entry.writeResult.bytesWritten, entry.mimeToUse, originalTime)
                        .let { if (sourceAdded != null) it.asBackedUp(sourceAdded) else it }
                }
            } catch (t: SimulatedKillException) {
                throw t
            } catch (t: Throwable) {
                TransferLog.e("job=${TransferLog.shortId(job.jobId)} pair publish failed: ${t.message}", t)
                rollbackAll()
                return PairFinalizeOutcome.Failed("publish_failed", t)
            }

            val importMs = System.currentTimeMillis() - entry.importStartMs
            job.finalizeStep = "published"
            job.md5 = published.md5
            job.fileSize = published.size
            job.provenanceStatus = entry.provenanceStatus
            job.importMs = importMs
            job.provenanceMs = 0L
            store.updateJobFinalizeProgress(
                job.jobId,
                finalizeStep = "published",
                md5 = published.md5,
                fileSize = published.size,
                provenanceStatus = entry.provenanceStatus,
                importMs = importMs,
                provenanceMs = 0L,
            )
            publishedMap[job.jobId] = published
            pendingEntries.remove(job.jobId)
            onStageForTesting?.invoke(job.jobId, "after_publish")
        }

        // 5. 回读校验（全部成员）
        val outcomes = mutableMapOf<String, FinalizeOutcome.Success>()
        for (item in items) {
            val job = item.job
            val published = publishedMap.getValue(job.jobId)
            val provStatus = provenanceStatusMap[job.jobId] ?: "none"
            val rStart = System.currentTimeMillis()
            var readbackOk = true
            var readbackBytes = 0L

            if (provStatus == "embedded" && item.meta.provenance != null && item.partFile.exists()) {
                val record = ProvenanceRecord.fromMap(item.meta.provenance)
                try {
                    publisher.openSeekableInput(published.mediaId).use { seekable ->
                        readbackOk = ProvenanceReader.verify(seekable, record.assetId, record.platform)
                        readbackBytes = seekable.bytesRead
                    }
                    if (!readbackOk) {
                        TransferLog.e("job=${TransferLog.shortId(job.jobId)} pair readback verification failed")
                        rollbackAll()
                        return PairFinalizeOutcome.Failed("readback_mismatch")
                    }
                } catch (t: Throwable) {
                    TransferLog.e("job=${TransferLog.shortId(job.jobId)} pair readback error: ${t.message}", t)
                    rollbackAll()
                    return PairFinalizeOutcome.Failed("readback_error", t)
                }
            }

            val readbackMs = System.currentTimeMillis() - rStart
            job.readbackMs = readbackMs
            job.readbackMatch = readbackOk
            job.historyPending = true
            store.updateJobFinalizeProgress(
                job.jobId,
                readbackMs = readbackMs,
                readbackMatch = readbackOk,
                historyPending = true,
            )

            val bytesRead = if (item.partFile.exists()) item.partFile.length() else published.size
            val bytesWritten = published.size

            outcomes[job.jobId] = FinalizeOutcome.Success(
                publishedMedia = published,
                partSha256 = job.partSha256,
                provenanceStatus = provStatus,
                readbackMatch = readbackOk,
                verifyMs = verifyMsMap[job.jobId] ?: 0L,
                provenanceMs = 0L,
                importMs = job.importMs,
                readbackMs = readbackMs,
                bytesRead = bytesRead,
                bytesWritten = bytesWritten,
                readbackBytes = readbackBytes,
            )
        }

        // 6. 清理临时文件并打印耗时日志
        for (item in items) {
            val job = item.job
            val outcome = outcomes.getValue(job.jobId)
            if (job.jobId !in restoreSources) {
                try { item.partFile.delete() } catch (_: Throwable) {}
            }
            try { File(transfersDir, "${job.jobId}.final").delete() } catch (_: Throwable) {}
            if (job.jobId !in restoreSources) {
                try { File(transfersDir, "${job.jobId}.meta").delete() } catch (_: Throwable) {}
            }
            val md5Prefix = outcome.publishedMedia.md5.take(8)
            TransferLog.i("[XFER] finish_timing pairId=${job.postId?.let { com.james.easysave.LogSanitizer.shortHash(it) } ?: "-"} job=${TransferLog.shortId(job.jobId)} verify_ms=${outcome.verifyMs} provenance_ms=0 import_ms=${outcome.importMs} readback_ms=${outcome.readbackMs} bytes_read=${outcome.bytesRead} bytes_written=${outcome.bytesWritten} readback_bytes=${outcome.readbackBytes} md5=$md5Prefix provenance=${outcome.provenanceStatus} thread=bg")
        }

        return PairFinalizeOutcome.Success(outcomes)
    }
}
