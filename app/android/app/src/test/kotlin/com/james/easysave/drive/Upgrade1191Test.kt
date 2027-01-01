package com.james.easysave.drive

import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * The upload database of a v1.19.1 install, opened by this version (build 223).
 * The tables are copied from the v1.19.1 sources and must not follow later changes.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Upgrade1191Test {
    private val context = RuntimeEnvironment.getApplication()

    private companion object {
        const val VERSION = 11
        val SCHEMA = listOf(
            "CREATE TABLE IF NOT EXISTS drive_upload_sessions (upload_id TEXT PRIMARY KEY, " +
                "local_path TEXT NOT NULL, file_name TEXT NOT NULL, mime_type TEXT NOT NULL, " +
                "folder_id TEXT NOT NULL, asset_id TEXT, file_size INTEGER NOT NULL, " +
                "local_md5 TEXT NOT NULL, session_uri TEXT, uploaded_bytes INTEGER NOT NULL DEFAULT 0, " +
                "state TEXT NOT NULL, drive_file_id TEXT, error_message TEXT, " +
                "updated_at INTEGER NOT NULL)",
            "CREATE TABLE IF NOT EXISTS drive_post_cache (drive_file_id TEXT PRIMARY KEY, " +
                "post_key TEXT NOT NULL, modified_time TEXT, md5_checksum TEXT, " +
                "json_content TEXT NOT NULL, fetched_at INTEGER NOT NULL)",
            "CREATE INDEX IF NOT EXISTS idx_drive_post_cache_post_key ON drive_post_cache(post_key)",
            "CREATE TABLE IF NOT EXISTS drive_remote_media_cache (drive_file_id TEXT PRIMARY KEY, " +
                "asset_id TEXT NOT NULL, size INTEGER NOT NULL DEFAULT 0, md5 TEXT, modified_time TEXT, " +
                "trashed INTEGER NOT NULL DEFAULT 0, platform TEXT NOT NULL DEFAULT '', " +
                "post_id TEXT NOT NULL DEFAULT '', item_index INTEGER NOT NULL DEFAULT 1, " +
                "role TEXT NOT NULL DEFAULT 'main', updated_at INTEGER NOT NULL DEFAULT 0)",
            "" +
                "CREATE INDEX IF NOT EXISTS idx_drive_remote_media_asset_id ON drive_remote_media_cache(asset_id)",
            "CREATE TABLE IF NOT EXISTS drive_posts (post_key TEXT PRIMARY KEY, " +
                "platform TEXT NOT NULL, post_id TEXT NOT NULL, source_url TEXT, title TEXT, " +
                "author TEXT, ai_label TEXT, ai_label_source TEXT, " +
                "downloaded_at INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL, " +
                "local_deleted_at INTEGER, last_written_tags_json TEXT, " +
                "last_written_tags_updated_at INTEGER)",
            "CREATE TABLE IF NOT EXISTS drive_folders (folder_key TEXT PRIMARY KEY, " +
                "folder_id TEXT NOT NULL, parent_id TEXT NOT NULL, name TEXT NOT NULL, " +
                "updated_at INTEGER NOT NULL)",
            "CREATE TABLE IF NOT EXISTS drive_upload_jobs (asset_id TEXT PRIMARY KEY, " +
                "media_id TEXT NOT NULL, platform TEXT NOT NULL, post_id TEXT NOT NULL, " +
                "item_index INTEGER NOT NULL, role TEXT NOT NULL, file_name TEXT NOT NULL, " +
                "mime_type TEXT NOT NULL, downloaded_at INTEGER NOT NULL, " +
                "expected_size INTEGER NOT NULL, uploaded_bytes INTEGER NOT NULL DEFAULT 0, " +
                "state TEXT NOT NULL, reason TEXT, drive_file_id TEXT, folder_id TEXT, session_uri TEXT, " +
                "updated_at INTEGER NOT NULL, queue_hidden INTEGER NOT NULL DEFAULT 0, " +
                "kind TEXT NOT NULL DEFAULT 'media', md5 TEXT, local_deleted_at INTEGER, " +
                "added_at INTEGER, completed_at INTEGER, upload_success_at INTEGER, " +
                "upload_success_account TEXT, upload_success_file_id TEXT, upload_success_md5 TEXT, " +
                "upload_success_size INTEGER)",
            "CREATE TABLE IF NOT EXISTS local_md5(media_id TEXT PRIMARY KEY, size INTEGER NOT NULL, " +
                "modified_at INTEGER NOT NULL, md5 TEXT NOT NULL)",
        )
        val TABLES = listOf(
            "drive_upload_sessions", "drive_folders", "drive_upload_jobs", "drive_posts",
            "drive_post_cache", "drive_remote_media_cache", "local_md5",
        )
    }

    private fun seed(name: String) = context.openOrCreateDatabase(name, 0, null).use { db ->
        SCHEMA.forEach(db::execSQL)
        fun job(
            id: String, state: String, drive: String?, reason: String? = null, kind: String = "media",
            receiptFile: String? = null, receiptMd5: String = "abc", receiptSize: Long = 10,
        ) = db.execSQL(
            "INSERT INTO drive_upload_jobs(asset_id, media_id, platform, post_id, item_index, role, file_name, " +
                "mime_type, downloaded_at, expected_size, uploaded_bytes, state, reason, drive_file_id, updated_at, " +
                "kind, md5, added_at, completed_at, upload_success_at, upload_success_account, " +
                "upload_success_file_id, upload_success_md5, upload_success_size) " +
                "VALUES(?, ?, 'xhs', 'p', 1, 'main', 'f', 'image/jpeg', 1, 10, 10, ?, ?, ?, 2, ?, 'abc', 1, 2, ?, ?, ?, ?, ?)",
            arrayOf<Any?>(
                id, "m_$id", state, reason, drive, kind,
                receiptFile?.let { 3L }, receiptFile?.let { "account" }, receiptFile,
                receiptFile?.let { receiptMd5 }, receiptFile?.let { receiptSize },
            ),
        )
        job("proved", "done", "d1", receiptFile = "d1", receiptMd5 = "ABC")
        job("old", "done", "d2")
        job("other_file", "done", "d3", receiptFile = "d0")
        job("other_md5", "done", "d4", receiptFile = "d4", receiptMd5 = "zzz")
        job("other_size", "done", "d5", receiptFile = "d5", receiptSize = 9)
        job("missing", "cloud_missing", "d6")
        job("confirm", "skipped", "d7", reason = "confirm_copy")
        job("differs", "skipped", "d8", reason = "local_md5")
        job("waiting", "waiting_wifi", null)
        job("post:xhs:p", "done", "json", kind = "post")
        db.execSQL("INSERT INTO drive_folders VALUES('root', 'folder', 'parent', 'EasySave', 1)")
        db.execSQL(
            "INSERT INTO drive_posts(post_key, platform, post_id, title, downloaded_at, updated_at, " +
                "last_written_tags_json, last_written_tags_updated_at) VALUES('xhs:p', 'xhs', 'p', 't', 1, 2, '[\"a\"]', 5)",
        )
        db.execSQL("INSERT INTO drive_remote_media_cache(drive_file_id, asset_id, size, md5) VALUES('d2', 'old', 10, 'abc')")
        db.execSQL("INSERT INTO drive_post_cache(drive_file_id, post_key, json_content, fetched_at) VALUES('json', 'xhs:p', '{}', 1)")
        db.execSQL("INSERT INTO local_md5 VALUES('m_old', 10, 5, 'abc')")
        db.version = VERSION
    }

    /** Every row with its v1.19.1 columns. */
    private fun dump(db: SQLiteDatabase, columns: Map<String, List<String>>) = columns.mapValues { (table, names) ->
        db.rawQuery("SELECT ${names.joinToString()} FROM $table ORDER BY 1", null).use { row ->
            buildList { while (row.moveToNext()) add(names.indices.map(row::getString)) }
        }
    }

    private fun columns(db: SQLiteDatabase) = TABLES.associateWith { table ->
        db.rawQuery("PRAGMA table_info($table)", null).use { row ->
            buildList { while (row.moveToNext()) add(row.getString(1)) }
        }
    }

    @Test
    fun nothingOfAV1191DatabaseIsLost_andOnlyBackupsWithoutProofAreMarked() {
        val name = "upgrade1191.db"
        seed(name)
        val (columns, before) = context.openOrCreateDatabase(name, 0, null).use { db ->
            columns(db).let { it to dump(db, it) }
        }
        assertTrue(before.values.all { it.isNotEmpty() || it === before["drive_upload_sessions"] })

        repeat(2) {
            DriveUploadStore(context, name).use { store ->
                val db = store.readableDatabase
                assertEquals(DriveUploadStore.DB_VERSION, db.version)
                assertEquals(before, dump(db, columns))
                assertEquals(
                    setOf("old", "other_file", "other_md5", "other_size", "missing", "confirm"),
                    store.getAllJobs().filter { it.needsCheck }.map { it.assetId }.toSet(),
                )
                // Tables that came after v1.19.1 are there and usable.
                assertEquals(null, store.contentLink("old"))
                assertTrue(store.mismatchSeen("a$it", "d", 1).second)
            }
        }
    }

    @Test
    fun aMarkThatWasRemovedStaysRemoved() {
        val name = "upgrade1191_settled.db"
        seed(name)
        DriveUploadStore(context, name).use { it.upsertJob(it.getJob("old")!!.copy(needsCheck = false)) }
        DriveUploadStore(context, name).use {
            assertEquals(false, it.getJob("old")!!.needsCheck)
            assertEquals(true, it.getJob("missing")!!.needsCheck)
        }
    }
}
