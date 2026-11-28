package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveUploadStoreMigrationTest {

    private class LegacyV1Helper(context: Context, name: String) :
        SQLiteOpenHelper(context, name, null, 1) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE drive_upload_sessions (
                    upload_id TEXT PRIMARY KEY,
                    local_path TEXT NOT NULL,
                    file_name TEXT NOT NULL,
                    mime_type TEXT NOT NULL,
                    folder_id TEXT NOT NULL,
                    asset_id TEXT,
                    file_size INTEGER NOT NULL,
                    local_md5 TEXT NOT NULL,
                    session_uri TEXT,
                    uploaded_bytes INTEGER NOT NULL DEFAULT 0,
                    state TEXT NOT NULL,
                    drive_file_id TEXT,
                    error_message TEXT,
                    updated_at INTEGER NOT NULL
                )
                """.trimIndent(),
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {}
    }

    @Test
    fun `migrates v1 to v3`() {
        val context = RuntimeEnvironment.getApplication()
        val dbName = "drive_mig_test_${System.nanoTime()}.db"
        LegacyV1Helper(context, dbName).use { v1 ->
            v1.writableDatabase.execSQL(
                """
                INSERT INTO drive_upload_sessions VALUES (
                    'u1', '/p', 'f.jpg', 'image/jpeg', 'fld', 'xhs:1#1:main',
                    100, 'abc', 'https://u', 50, 'running', null, null, 12345
                )
                """.trimIndent(),
            )
        }

        DriveUploadStore(context, dbName).use { store ->
            assertNotNull(store.get("u1"))
            store.putFolderId("root/EasySave", "f1", "root", "EasySave")
            assertEquals("f1", store.getFolderId("root/EasySave"))

            val job = DriveUploadJob(
                assetId = "xhs:1#1:main",
                mediaId = "10",
                platform = "xhs",
                postId = "1",
                itemIndex = 1,
                role = "main",
                fileName = "f.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1700000000000L,
                expectedSize = 100L,
            )
            store.upsertJob(job)
            assertEquals(1, store.getAllJobs().size)
            assertEquals("xhs:1#1:main", store.getJob("xhs:1#1:main")?.assetId)
        }
    }
}
