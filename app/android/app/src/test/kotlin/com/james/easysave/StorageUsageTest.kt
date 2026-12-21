package com.james.easysave

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class StorageUsageTest {
    @Test fun databaseFamiliesAndPrivateFiles() {
        for ((file, key) in mapOf(
            "databases/easysave_history.db" to "history", "databases/drive_upload.db" to "drive",
            "databases/transfer.db" to "transferDb", "no_backup/androidx.work.workdb" to "work",
            "databases/history_restore_shadow.db" to "shadow"
        )) {
            for (suffix in listOf("", "-wal", "-shm", "-journal")) {
                assertEquals(key, StorageUsage.category(file + suffix))
            }
        }
        assertEquals("freed", StorageUsage.category("files/freed_thumbs/1.jpg"))
        assertEquals("transfers", StorageUsage.category("files/transfers/token.part"))
        assertEquals("unknown", StorageUsage.category("files/transfers-old/a"))
        assertEquals("parser", StorageUsage.category("files/parser_v2/old/a"))
        assertEquals("hd", StorageUsage.category("cache/preview_hd_v2/a"))
        assertEquals("sites", StorageUsage.category("app_webview/Default/Cookies"))
    }

    @Test fun totalsDoNotExposeNamesOrChangeFiles() {
        val root = kotlin.io.path.createTempDirectory("usage").toFile()
        try {
            val db = File(root, "databases").apply { mkdir() }
            for (suffix in listOf("", "-wal", "-shm")) {
                File(db, "drive_upload.db$suffix").writeBytes(ByteArray(9))
            }
            File(root, "private").writeBytes(ByteArray(4))
            val totals = StorageUsage.Totals()
            totals.visit(root)
            assertEquals(mapOf("drive" to 27L, "unknown" to 4L), totals.bytes)
            assertEquals(mapOf("drive" to 3, "unknown" to 1), totals.counts)
            assertEquals(3, db.listFiles()!!.size)
            totals.visit(root) { true }
            assertEquals(4L, totals.bytes["unknown"])
        } finally {
            root.deleteRecursively()
        }
    }
}
