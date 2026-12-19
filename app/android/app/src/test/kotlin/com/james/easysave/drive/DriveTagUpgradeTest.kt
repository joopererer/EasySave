package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveTagUpgradeTest {
    @Test fun startupAndReconcileSkipThousandUntaggedLegacyPosts() = runBlocking {
        val ctx: Context = RuntimeEnvironment.getApplication()
        val name = "legacy_upload"
        val count = 1000
        DriveUploadStore(ctx, name).use { legacy ->
            val db = legacy.writableDatabase
            db.beginTransaction()
            try {
                // Recreate just the v9 posts table. The other tables did not change.
                db.execSQL("DROP TABLE drive_posts")
                db.execSQL("""CREATE TABLE drive_posts(post_key TEXT PRIMARY KEY,platform TEXT NOT NULL,
                    post_id TEXT NOT NULL,source_url TEXT,title TEXT,author TEXT,ai_label TEXT,
                    ai_label_source TEXT,downloaded_at INTEGER NOT NULL DEFAULT 0,updated_at INTEGER NOT NULL,
                    local_deleted_at INTEGER)""")
                for (i in 1..count) {
                    db.execSQL("INSERT INTO drive_posts(post_key,platform,post_id,updated_at) VALUES('xhs:$i','xhs','$i',1)")
                    legacy.upsertPostCache(DriveCachedPost("file$i", "xhs:$i",
                        jsonContent = """{"schema":1,"platform":"xhs","postId":"$i"}""", fetchedAt = 1L))
                    legacy.upsertJob(DriveUploadJob(
                        assetId = "xhs:$i#1:main", mediaId = "$i", platform = "xhs", postId = "$i",
                        itemIndex = 1, role = "main", fileName = "a.jpg", mimeType = "image/jpeg",
                        downloadedAt = 1L, expectedSize = 10L, state = DriveJobState.DONE, driveFileId = "media$i",
                    ))
                }
                db.version = 9
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
        }
        ctx.openOrCreateDatabase("legacy_history", 0, null).use { history ->
            history.execSQL("CREATE TABLE history_records(platform TEXT,post_id TEXT,tags_updated_at INTEGER)")
            history.execSQL("CREATE TABLE tags(id INTEGER,name TEXT,normalized_name TEXT)")
            history.execSQL("CREATE TABLE post_tags(post_key TEXT,tag_id INTEGER)")
            history.execSQL("""WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<$count)
                INSERT INTO history_records SELECT 'xhs',i,NULL FROM n""")
            DriveUploadStore(ctx, name).use { store ->
                assertEquals(10, store.readableDatabase.version)
                store.readableDatabase.rawQuery("SELECT count(*) FROM drive_posts WHERE last_written_tags_json IS NULL AND last_written_tags_updated_at IS NULL", null).use {
                    assertTrue(it.moveToFirst())
                    assertEquals(count, it.getInt(0))
                }
                val catalog = DriveHistoryCatalog(sourceFactory = {
                    SqliteHistoryCatalogSource(ctx, SQLiteDatabase.openDatabase(history.path, null, SQLiteDatabase.OPEN_READONLY))
                })
                assertEquals(count, catalog.versions().size)
                assertTrue(catalog.versions().values.all { it == 0L })
                var enabled = true
                val sync = DrivePostTags(catalog, store) { enabled }
                val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
                try {
                    val scheduler = DriveUploadScheduler(
                        store, store, DriveApiClient(), object : DriveTokenProvider {
                            override suspend fun getAccessToken(): String = error("No network allowed")
                            override suspend fun refreshAccessToken(failedToken: String): String = error("No network allowed")
                        }, { null }, object : NetworkCapabilityChecker {
                            override fun isDefaultNetworkValidated() = true
                            override fun isDefaultNetworkUnmetered() = false
                        }, scope, initialWifiOnly = true, postTags = sync,
                        postJsonBuilder = { _, _ -> error("Should wait for Wi-Fi") },
                    )
                    scheduler.restoreFromStore()
                    scheduler.awaitActorIdle()
                    repeat(2) {
                        val status = sync.scan(scheduler, enqueue = true)
                        scheduler.awaitActorIdle()
                        for (field in listOf("queued", "pending", "waiting", "failed", "active")) {
                            assertEquals(0, status[field])
                        }
                        assertTrue(store.getAllJobs().none { it.kind == DriveUploadJob.KIND_POST })
                    }
                    history.execSQL("UPDATE history_records SET tags_updated_at=123 WHERE post_id='7'")
                    history.execSQL("INSERT INTO tags VALUES(1,'Travel','travel')")
                    history.execSQL("INSERT INTO post_tags VALUES('xhs:7',1)")
                    enabled = false
                    assertEquals(0, sync.scan(scheduler, enqueue = true)["queued"])
                    enabled = true
                    val status = sync.scan(scheduler, enqueue = true)
                    assertEquals(1, status["queued"])
                    assertEquals(1, status["waitingWifi"])
                    scheduler.awaitActorIdle()
                    val job = store.getAllJobs().single { it.kind == DriveUploadJob.KIND_POST }
                    assertEquals("post:xhs:7", job.assetId)
                    assertEquals(DriveJobState.WAITING_WIFI, job.state)
                    assertEquals(0, sync.scan(scheduler, enqueue = true)["queued"])
                } finally {
                    scope.coroutineContext.job.cancelAndJoin()
                }
            }
        }
    }
}
