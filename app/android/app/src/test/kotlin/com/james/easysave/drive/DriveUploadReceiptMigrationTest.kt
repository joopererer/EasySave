package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveUploadReceiptMigrationTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun seed(name: String) {
        context.openOrCreateDatabase(name, 0, null).use { db ->
            db.execSQL("""
                CREATE TABLE drive_upload_jobs(
                asset_id TEXT PRIMARY KEY, media_id TEXT NOT NULL, platform TEXT NOT NULL,
                post_id TEXT NOT NULL, item_index INTEGER NOT NULL, role TEXT NOT NULL,
                file_name TEXT NOT NULL, mime_type TEXT NOT NULL, downloaded_at INTEGER NOT NULL,
                expected_size INTEGER NOT NULL, uploaded_bytes INTEGER NOT NULL DEFAULT 0,
                state TEXT NOT NULL, reason TEXT, drive_file_id TEXT, folder_id TEXT,
                session_uri TEXT, updated_at INTEGER NOT NULL, queue_hidden INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL DEFAULT 'media', md5 TEXT, local_deleted_at INTEGER,
                added_at INTEGER, completed_at INTEGER)
            """.trimIndent())
            db.execSQL("""INSERT INTO drive_upload_jobs
                (asset_id,media_id,platform,post_id,item_index,role,file_name,mime_type,
                 downloaded_at,expected_size,uploaded_bytes,state,drive_file_id,updated_at,kind,md5,added_at,completed_at)
                VALUES('asset','media','xhs','p',1,'main','p.jpg','image/jpeg',1,10,10,'done','drive',2,'media','abc',1,2),
                      ('post:xhs:p','','xhs','p',0,'post_tags','p.json','application/json',3,0,20,'done','json',5,'post','def',3,5),
                      ('waiting','media2','xhs','p',2,'main','q.jpg','image/jpeg',3,30,0,'waiting_wifi',NULL,4,'media',NULL,3,NULL)
            """.trimIndent())
            db.version = 10
        }
    }

    private fun originalRows(db: SQLiteDatabase): List<List<String?>> =
        db.rawQuery("""SELECT asset_id,media_id,role,kind,state,drive_file_id,md5,added_at,completed_at
            FROM drive_upload_jobs ORDER BY asset_id""".trimIndent(), null).use { cursor ->
            buildList {
                while (cursor.moveToNext()) add((0 until cursor.columnCount).map { cursor.getString(it) })
            }
        }

    @Test fun v10ToV11PreservesJobsAndDoesNotInventReceipts() {
        val name = "receipt_migration"
        seed(name)
        val original = context.openOrCreateDatabase(name, 0, null).use(::originalRows)
        DriveUploadStore(context, name).use { store ->
            val db = store.readableDatabase
            assertEquals(11, db.version)
            assertEquals(original, originalRows(db))
            db.rawQuery("SELECT upload_success_at,upload_success_account,upload_success_file_id,upload_success_md5,upload_success_size FROM drive_upload_jobs", null).use {
                assertEquals(3, it.count)
                while (it.moveToNext()) assertTrue((0 until it.columnCount).all(it::isNull))
            }
            val old = store.getJob("asset")!!
            store.upsertJob(old.copy(
                uploadSuccessAt = 100L,
                uploadSuccessAccount = "account",
                uploadSuccessFileId = "drive",
                uploadSuccessMd5 = "abc",
                uploadSuccessSize = 10L,
            ))
            assertEquals(2L, store.getJob("asset")!!.completedAt)
            assertEquals(100L, store.getJob("asset")!!.uploadSuccessAt)
            assertEquals("account", store.getJob("asset")!!.uploadSuccessAccount)
            assertNull(store.getJob("post:xhs:p")!!.uploadSuccessAt)
        }
    }

    @Test fun migrationFailureRollsBackSchemaAndData() {
        val name = "receipt_rollback"
        seed(name)
        val original = context.openOrCreateDatabase(name, 0, null).use(::originalRows)
        val migration = DriveUploadStore(context, name)
        val failing = object : SQLiteOpenHelper(context, name, null, 11) {
            override fun onCreate(db: SQLiteDatabase) = error("unexpected create")
            override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
                migration.onUpgrade(db, oldVersion, newVersion)
                error("injected migration failure")
            }
        }
        try {
            failing.writableDatabase
            fail("migration should fail")
        } catch (_: IllegalStateException) {
            // SQLiteOpenHelper must roll back the upgrade and its version.
        } finally {
            failing.close()
            migration.close()
        }
        context.openOrCreateDatabase(name, 0, null).use { db ->
            assertEquals(10, db.version)
            assertEquals(original, originalRows(db))
            db.rawQuery("PRAGMA table_info(drive_upload_jobs)", null).use {
                while (it.moveToNext()) assertFalse(it.getString(1).startsWith("upload_success_"))
            }
        }
    }
}
