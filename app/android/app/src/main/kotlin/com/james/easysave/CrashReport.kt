package com.james.easysave

import android.app.Application
import android.content.Context
import android.util.AtomicFile
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

class EasySaveApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        NativeLog.init(this)
        PreviewPool.init(this)
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                CrashReport.record(
                    this,
                    error.javaClass.simpleName,
                    if (thread === mainLooper.thread) "main" else "worker",
                    error.stackTrace.take(5).map { "${it.className}.${it.methodName}" },
                )
            } finally {
                previous?.uncaughtException(thread, error)
            }
        }
    }
}

object CrashReport {
    private val symbol = Regex("[A-Za-z0-9_.$<>-]{1,180}")

    private fun file(context: Context) = AtomicFile(File(context.filesDir, "last_crash"))

    @Synchronized
    fun record(context: Context, type: String, thread: String, frames: List<String>) {
        val report = file(context)
        val top = frames.filter(symbol::matches).take(5).joinToString(",")
        val category = type.takeIf(symbol::matches) ?: "Unknown"
        val entry = "[CRASH] last type=$category thread=$thread at=${System.currentTimeMillis()} top=$top"
        runCatching {
            val stream = report.startWrite()
            try {
                stream.write(entry.toByteArray(Charsets.UTF_8))
                report.finishWrite(stream)
            } catch (error: Exception) {
                report.failWrite(stream)
            }
        }
    }

    @Synchronized
    private fun take(context: Context): String? {
        val report = file(context)
        return runCatching { report.readFully().toString(Charsets.UTF_8) }.getOrNull()?.also {
            report.delete()
            Log.e("EasySaveCrash", it)
        }
    }

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "easysave/crash").setMethodCallHandler { call, result ->
            when (call.method) {
                "take" -> result.success(take(context))
                "record" -> {
                    record(
                        context,
                        call.argument<String>("type") ?: "Unknown",
                        "dart",
                        call.argument<List<String>>("frames").orEmpty(),
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }
}
