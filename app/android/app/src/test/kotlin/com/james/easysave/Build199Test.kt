package com.james.easysave

import android.app.NotificationManager
import android.content.Context
import com.james.easysave.drive.DriveJobState
import com.james.easysave.drive.DriveUploadJob
import com.james.easysave.drive.DriveUploadStore
import com.james.easysave.transfer.DriveRestoreQueue
import com.james.easysave.transfer.TransferMeta
import com.james.easysave.transfer.TransferScheduler
import com.james.easysave.transfer.TransferStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Build199Test {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    @Test
    fun theResultOpensTheLastRun_theReminderTheList() {
        val shown = shadowOf(context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
        fun route(id: Int) = shadowOf(shown.getNotification(id).contentIntent).savedIntent.getStringExtra("open_route")
        AutoFree.notify(context, "标题", "正文")
        assertEquals("auto_free_preview", route(AutoFree.NOTIFICATION_ID))
        AutoFree.notifyResult(context, "释放成功 1 个文件")
        assertEquals("auto_free_result", route(AutoFree.RESULT_NOTIFICATION_ID))
    }

    @Test
    fun clearingTakesOneCategoryAndLeavesRecentFiles() {
        val base = kotlin.io.path.createTempDirectory("clear").toFile()
        try {
            val now = System.currentTimeMillis()
            fun file(path: String, age: Long) = File(base, path).apply {
                parentFile!!.mkdirs()
                writeBytes(ByteArray(7))
                setLastModified(now - age)
            }
            val old = file("cache/preview_hd_v2/key/old", 3_600_000)
            val recent = file("cache/preview_hd_v2/key/new", 1_000)
            // Thumbnails carry their expiry as the date.
            val thumb = file("cache/easysave_thumbnails/a", -600_000)
            val freed = file("files/freed_thumbs/1.jpg", 3_600_000)
            val kept = listOf(
                file("databases/easysave_history.db", 3_600_000),
                file("databases/history_restore_shadow.db", 3_600_000),
                file("app_webview/Default/Cookies", 3_600_000),
                file("files/transfers/a.part", 3_600_000),
            )
            assertEquals(7L, StorageUsage.clear(base, "hd", now))
            assertFalse(old.exists())
            assertTrue(recent.exists() && thumb.exists() && freed.exists())
            assertEquals(7L, StorageUsage.clear(base, "preview", now))
            assertEquals(7L, StorageUsage.clear(base, "freed", now))
            for (key in listOf("history", "shadow", "sites", "transfers", "unknown", "")) {
                assertNull(StorageUsage.clear(context, key))
                assertEquals(0L, StorageUsage.clear(base, key, now))
            }
            assertTrue(kept.all { it.exists() })
        } finally {
            base.deleteRecursively()
        }
    }

    @Test
    fun halfALivePhotoIsFetchedAloneAfterTheWholePairWasChecked() {
        context.getSharedPreferences("drive_prototype_prefs", Context.MODE_PRIVATE).edit()
            .putString("account_email", "user@example.com").putBoolean("has_drive_scope", true)
            .putBoolean("needs_reauth", false).commit()
        DriveUploadStore(context).use { db ->
            for ((role, mime) in mapOf(
                "main" to "image/jpeg", "live_video" to "video/mp4", "xmp" to "application/rdf+xml",
            )) {
                db.upsertJob(
                    DriveUploadJob(
                        "xhs:test#1:$role", role, "xhs", "test", 1, role, "test.$role", mime, 1L, 3L,
                        state = DriveJobState.DONE, driveFileId = role, md5 = "900150983cd24fb0d6963f7d28e17f72",
                    ),
                )
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        TransferStore(context).use { store ->
            val scheduler = TransferScheduler(store, scope = scope)
            try {
                val checked = mutableListOf<String>()
                val ids = runBlocking {
                    DriveRestoreQueue(context, scheduler, { 100_000L }).enqueueVerified(
                        listOf("main", "live_video").map {
                            mapOf(
                                "platform" to "xhs", "postId" to "test", "itemIndex" to 1, "role" to it,
                                "live" to true, "filename" to "test.jpg", "savedAt" to 1L, "present" to (it == "main"),
                            )
                        },
                    ) { checked.add(it.role) }
                }
                assertEquals(listOf("main", "live_video", "xmp"), checked)
                val source = TransferMeta.read(File(context.filesDir, "transfers/${ids.single()}.meta"))!!.driveRestore!!
                assertEquals("xhs:test#1:live_video", source.getString("assetId"))
                assertEquals(1, source.getInt("groupSize"))
            } finally {
                runBlocking(Dispatchers.IO) {
                    scheduler.shutdown()
                    withTimeout(5_000) { scope.coroutineContext[Job]!!.cancelAndJoin() }
                }
            }
        }
    }
}
