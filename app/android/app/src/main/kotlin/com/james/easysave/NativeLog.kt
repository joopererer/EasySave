package com.james.easysave

import android.content.Context
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.RandomAccessFile
import java.io.File
import java.time.OffsetDateTime
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.concurrent.locks.ReentrantLock
import java.util.concurrent.Executors

/** Native diagnostics sink shared with Dart's application-support DevLog. */
internal object NativeLog {
    private val disk = Executors.newSingleThreadExecutor()
    @Volatile private var appContext: Context? = null
    private val startTimeMs = System.currentTimeMillis()
    private const val fileName = "v16dl.log"
    // The prefix puts it with the other logs in the storage page.
    private const val eventsName = "v16dl.log.events"
    private const val EVENTS_LIMIT = 64 * 1024
    fun init(context: Context) {
        appContext = context.applicationContext
    }

    /** Waits until every line logged so far is in the file. Not for the main thread. */
    fun flush() {
        runCatching { disk.submit {}.get() }
    }

    fun register(context: Context, messenger: BinaryMessenger) {
        init(context)
        MethodChannel(messenger, "easysave/dev_log",
            io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()).setMethodCallHandler { call, result ->
            if (call.method == "append") {
                val line = call.arguments as String
                disk.execute { runCatching { NativeLogFileWriter(File(context.filesDir, fileName)).append(line) } }
                result.success(null)
                return@setMethodCallHandler
            }
            disk.execute {
            try {
                val writer = NativeLogFileWriter(File(context.filesDir, fileName))
                when (call.method) {
                    "append" -> writer.append(call.arguments as String)
                    "clear" -> {
                        writer.clear()
                        NativeLogFileWriter(File(context.filesDir, eventsName)).clear()
                    }
                    "export" -> {
                        val target = context.getExternalFilesDir(null)?.let { File(it, fileName) }
                        result.success(
                            target?.let {
                                writer.export(
                                    it,
                                    listOf(
                                        "key events" to File(context.filesDir, eventsName),
                                        "previous log" to File(context.filesDir, "$fileName.1"),
                                    ),
                                )
                            },
                        )
                        return@execute
                    }
                    else -> { result.notImplemented(); return@execute }
                }
                result.success(null)
            } catch (_: Exception) {
                result.error("LOG_IO", "Log operation failed", null)
            }
            }
        }
        i("NativeLog", "event=ready sink=files/v16dl.log transport=easysave/dev_log")
    }

    fun i(tag: String, message: String) = write(Log.INFO, tag, message)
    fun w(tag: String, message: String, error: Throwable? = null) =
        write(Log.WARN, tag, message, error)
    fun e(tag: String, message: String, error: Throwable? = null) =
        write(Log.ERROR, tag, message, error)

    /**
     * Keeps a rare but important event in a small file of its own, where the
     * ordinary lines cannot push it out. Counts and short hashes only.
     */
    fun event(tag: String, message: String) {
        val context = appContext ?: return
        val at = OffsetDateTime.now().truncatedTo(ChronoUnit.SECONDS).format(DateTimeFormatter.ISO_OFFSET_DATE_TIME)
        val line = "$at ${LogSanitizer.scrub("[$tag] $message", preserveDigests = true)}"
        disk.execute {
            runCatching { NativeLogFileWriter(File(context.filesDir, eventsName)).appendCapped(line, EVENTS_LIMIT) }
        }
    }

    private fun write(priority: Int, tag: String, message: String, error: Throwable? = null) {
        val line = LogSanitizer.scrub("[$tag] $message", preserveDigests = true)
        var safe = line.substringAfter("] ")
        if (tag == "V16DL" && !safe.startsWith("t=")) {
            safe = "t=${System.currentTimeMillis() - startTimeMs} $safe"
        }
        Log.println(priority, tag, safe)
        val context = appContext ?: return
        disk.execute {
        runCatching {
            val dir = context.filesDir
            if (!dir.exists()) dir.mkdirs()
            NativeLogFileWriter(File(dir, fileName)).append(
                "[${if (priority >= Log.ERROR) "ERROR" else if (priority >= Log.WARN) "WARN" else "INFO"}] [$tag] $safe\n"
            )
        }
        }
    }
}

internal class NativeLogFileWriter(
    private val file: File,
) {
    private companion object {
        val processLock = ReentrantLock()
    }

    fun append(line: String) {
        locked {
            val bytes = record(line)
            if (file.exists() && file.length() + bytes.size > 1024 * 1024) {
                val backup = File("${file.path}.1")
                if (backup.exists()) check(backup.delete())
                check(file.renameTo(backup))
            }
            RandomAccessFile(file, "rw").use { output ->
                output.seek(output.length())
                output.write(bytes)
                // Diagnostic lines need ordered visibility to export, not a
                // device-wide forced flush per thumbnail event. close() keeps
                // writes visible without turning logging into an fsync storm.
            }
        }
    }

    /** Appends to a file of at most [limit] bytes. The oldest lines make room. */
    fun appendCapped(line: String, limit: Int) {
        locked {
            val bytes = record(line)
            if (file.exists() && file.length() + bytes.size > limit) {
                // Half stays, so that not every line rewrites the file.
                val room = minOf(limit / 2, limit - bytes.size)
                val kept = ArrayDeque<ByteArray>()
                var size = 0
                for (old in file.readLines().asReversed()) {
                    val oldBytes = record(old)
                    if (size + oldBytes.size > room) break
                    kept.addFirst(oldBytes)
                    size += oldBytes.size
                }
                val next = File("${file.path}.tmp")
                next.outputStream().use { output -> kept.forEach(output::write) }
                if (file.exists()) check(file.delete())
                check(next.renameTo(file))
            }
            file.appendBytes(bytes)
        }
    }

    /** One line, whatever [line] contains. */
    private fun record(line: String): ByteArray =
        (line.trimEnd('\r', '\n').replace("\r", "\\r").replace("\n", "\\n") + "\n").toByteArray(Charsets.UTF_8)

    fun clear() = locked {
        file.delete()
        File("${file.path}.1").delete()
    }

    /** Copies the log to [target], after the files in [before], each under its title. */
    fun export(target: File, before: List<Pair<String, File>> = emptyList()): String? = locked {
        val parts = (before + ("current log" to file)).filter { it.second.exists() }
        if (parts.isEmpty()) null else {
            target.bufferedWriter().use { writer ->
                for ((title, part) in parts) {
                    if (before.isNotEmpty()) writer.appendLine("===== $title =====")
                    part.forEachLine { writer.appendLine(LogSanitizer.scrub(it, preserveDigests = true)) }
                }
            }
            target.path
        }
    }

    private fun <T> locked(action: () -> T): T {
        val lockFile = File("${file.path}.lock")
        lockFile.parentFile?.mkdirs()
        processLock.lock()
        try {
            RandomAccessFile(lockFile, "rw").use { lockHandle ->
                lockHandle.channel.lock().use {
                    return action()
                }
            }
        } finally {
            processLock.unlock()
        }
    }
}
