package com.james.easysave.drive

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

enum class DriveUploadState(val value: String) {
    QUEUED("queued"),
    RUNNING("running"),
    WAITING_NETWORK("waiting_network"),
    COMPLETED("completed"),
    FAILED("failed"),
    NEEDS_AUTH("needs_auth");

    companion object {
        fun fromValue(v: String?): DriveUploadState =
            entries.firstOrNull { it.value == v } ?: QUEUED
    }
}

data class DriveUploadSession(
    val uploadId: String,
    val localPath: String,
    val fileName: String,
    val mimeType: String,
    val folderId: String,
    val assetId: String?,
    val fileSize: Long,
    val localMd5: String,
    val sessionUri: String? = null,
    val uploadedBytes: Long = 0L,
    val state: DriveUploadState = DriveUploadState.QUEUED,
    val driveFileId: String? = null,
    val errorMessage: String? = null,
    val updatedAt: Long = System.currentTimeMillis(),
)

interface DriveSessionStore {
    fun upsert(session: DriveUploadSession)
    fun get(uploadId: String): DriveUploadSession?
    fun getLatest(): DriveUploadSession?
}

interface DriveFolderCache {
    fun getFolderId(folderKey: String): String?
    fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String)
    fun deleteFolderId(folderKey: String)
    fun clearAllFolders()
}

/**
 * Independent SQLite store (drive_upload.db) for persisting Drive resumable upload sessions
 * and cached folder IDs. Does not modify transfer.db schema.
 * Never stores access tokens or refresh tokens.
 */
class DriveUploadStore(context: Context, dbName: String = DB_NAME) :
    SQLiteOpenHelper(context, dbName, null, DB_VERSION),
    DriveSessionStore,
    DriveFolderCache {

    companion object {
        const val DB_NAME = "drive_upload.db"
        const val DB_VERSION = 2
        const val TABLE_SESSIONS = "drive_upload_sessions"
        const val TABLE_FOLDERS = "drive_folders"
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_SESSIONS (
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
        createFoldersTable(db)
    }

    private fun createFoldersTable(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_FOLDERS (
                folder_key TEXT PRIMARY KEY,
                folder_id TEXT NOT NULL,
                parent_id TEXT NOT NULL,
                name TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """.trimIndent(),
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            createFoldersTable(db)
        }
    }

    override fun upsert(session: DriveUploadSession) {
        val cv = ContentValues().apply {
            put("upload_id", session.uploadId)
            put("local_path", session.localPath)
            put("file_name", session.fileName)
            put("mime_type", session.mimeType)
            put("folder_id", session.folderId)
            put("asset_id", session.assetId)
            put("file_size", session.fileSize)
            put("local_md5", session.localMd5)
            put("session_uri", session.sessionUri)
            put("uploaded_bytes", session.uploadedBytes)
            put("state", session.state.value)
            put("drive_file_id", session.driveFileId)
            put("error_message", session.errorMessage)
            put("updated_at", session.updatedAt)
        }
        writableDatabase.insertWithOnConflict(TABLE_SESSIONS, null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    override fun get(uploadId: String): DriveUploadSession? {
        readableDatabase.query(
            TABLE_SESSIONS,
            null,
            "upload_id = ?",
            arrayOf(uploadId),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return DriveUploadSession(
                uploadId = cursor.getString(cursor.getColumnIndexOrThrow("upload_id")),
                localPath = cursor.getString(cursor.getColumnIndexOrThrow("local_path")),
                fileName = cursor.getString(cursor.getColumnIndexOrThrow("file_name")),
                mimeType = cursor.getString(cursor.getColumnIndexOrThrow("mime_type")),
                folderId = cursor.getString(cursor.getColumnIndexOrThrow("folder_id")),
                assetId = cursor.getString(cursor.getColumnIndexOrThrow("asset_id")),
                fileSize = cursor.getLong(cursor.getColumnIndexOrThrow("file_size")),
                localMd5 = cursor.getString(cursor.getColumnIndexOrThrow("local_md5")),
                sessionUri = cursor.getString(cursor.getColumnIndexOrThrow("session_uri")),
                uploadedBytes = cursor.getLong(cursor.getColumnIndexOrThrow("uploaded_bytes")),
                state = DriveUploadState.fromValue(cursor.getString(cursor.getColumnIndexOrThrow("state"))),
                driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
                errorMessage = cursor.getString(cursor.getColumnIndexOrThrow("error_message")),
                updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
            )
        }
    }

    override fun getLatest(): DriveUploadSession? {
        readableDatabase.query(
            TABLE_SESSIONS,
            null,
            null,
            null,
            null,
            null,
            "updated_at DESC",
            "1",
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return DriveUploadSession(
                uploadId = cursor.getString(cursor.getColumnIndexOrThrow("upload_id")),
                localPath = cursor.getString(cursor.getColumnIndexOrThrow("local_path")),
                fileName = cursor.getString(cursor.getColumnIndexOrThrow("file_name")),
                mimeType = cursor.getString(cursor.getColumnIndexOrThrow("mime_type")),
                folderId = cursor.getString(cursor.getColumnIndexOrThrow("folder_id")),
                assetId = cursor.getString(cursor.getColumnIndexOrThrow("asset_id")),
                fileSize = cursor.getLong(cursor.getColumnIndexOrThrow("file_size")),
                localMd5 = cursor.getString(cursor.getColumnIndexOrThrow("local_md5")),
                sessionUri = cursor.getString(cursor.getColumnIndexOrThrow("session_uri")),
                uploadedBytes = cursor.getLong(cursor.getColumnIndexOrThrow("uploaded_bytes")),
                state = DriveUploadState.fromValue(cursor.getString(cursor.getColumnIndexOrThrow("state"))),
                driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
                errorMessage = cursor.getString(cursor.getColumnIndexOrThrow("error_message")),
                updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
            )
        }
    }

    override fun getFolderId(folderKey: String): String? {
        readableDatabase.query(
            TABLE_FOLDERS,
            arrayOf("folder_id"),
            "folder_key = ?",
            arrayOf(folderKey),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return cursor.getString(0)
        }
    }

    override fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String) {
        val cv = ContentValues().apply {
            put("folder_key", folderKey)
            put("folder_id", folderId)
            put("parent_id", parentId)
            put("name", name)
            put("updated_at", System.currentTimeMillis())
        }
        writableDatabase.insertWithOnConflict(TABLE_FOLDERS, null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    override fun deleteFolderId(folderKey: String) {
        writableDatabase.delete(TABLE_FOLDERS, "folder_key = ?", arrayOf(folderKey))
    }

    override fun clearAllFolders() {
        writableDatabase.delete(TABLE_FOLDERS, null, null)
    }
}
