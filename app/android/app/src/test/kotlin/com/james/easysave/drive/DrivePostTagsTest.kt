package com.james.easysave.drive

import com.james.easysave.transfer.NetworkCapabilityChecker
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import java.security.MessageDigest
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import mockwebserver3.Dispatcher
import mockwebserver3.RecordedRequest
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DrivePostTagsTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val key = "xhs:p"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val server = MockWebServer()
    private lateinit var db: SQLiteDatabase
    private lateinit var store: DriveUploadStore
    private lateinit var sync: DrivePostTags
    private var enabled = true
    private val states = Channel<DriveJobState>(Channel.UNLIMITED)

    @Before fun setup() {
        server.start()
        db = context.openOrCreateDatabase("tag_history", 0, null)
        db.execSQL("CREATE TABLE history_records(platform,post_id,tags_updated_at INTEGER)")
        db.execSQL("CREATE TABLE tags(id,name,normalized_name)")
        db.execSQL("CREATE TABLE post_tags(post_key,tag_id)")
        db.execSQL("INSERT INTO history_records VALUES('xhs','p',1)")
        db.execSQL("INSERT INTO tags VALUES(1,'One','one')")
        db.execSQL("INSERT INTO post_tags VALUES('xhs:p',1)")
        store = DriveUploadStore(context, "tag_store")
        val catalog = DriveHistoryCatalog(sourceFactory = {
            SqliteHistoryCatalogSource(context, SQLiteDatabase.openDatabase(db.path, null, SQLiteDatabase.OPEN_READONLY))
        })
        sync = DrivePostTags(catalog, store) { enabled }
        store.upsertJob(DriveUploadJob(
            assetId = "xhs:p#1:main", mediaId = "1", platform = "xhs", postId = "p",
            itemIndex = 1, role = "main", fileName = "a.jpg", mimeType = "image/jpeg",
            downloadedAt = 100L, expectedSize = 10L, state = DriveJobState.DONE, driveFileId = "media",
        ))
    }

    @After fun finish() {
        runBlocking { scope.coroutineContext.job.cancelAndJoin() }
        server.close()
        db.close()
        store.close()
    }

    private fun body() = NativePostJsonBuilder(store, store).build("xhs", "p", sync.forWrite(key))!!

    private suspend fun scheduler(build: () -> String = ::body): DriveUploadScheduler {
        val sched = DriveUploadScheduler(
            store, store, DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload")),
            tokens, { null }, object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = true
                override fun isDefaultNetworkUnmetered() = false
            }, scope, eventListener = { if (it.assetId == "post:$key") states.trySend(it.state) },
            postJsonBuilder = { _, _ -> build() }, postTags = sync, initialWifiOnly = true,
        )
        sched.restoreFromStore()
        sched.awaitActorIdle()
        return sched
    }

    private suspend fun awaitState(expected: DriveJobState) {
        withTimeout(10000) {
            while (true) {
                val state = states.receive()
                if (state == expected) break
                assertNotEquals(DriveJobState.FAILED, state)
            }
        }
    }

    private fun known() = store.upsertPostCache(DriveCachedPost("post1", key, jsonContent = "{}", fetchedAt = 1L))

    @Test fun v9UpgradeKeepsDeletedMetadataAndStartsWithoutSnapshot() {
        context.openOrCreateDatabase("old9", 0, null).use {
            it.execSQL("CREATE TABLE drive_posts(post_key TEXT PRIMARY KEY,platform TEXT,post_id TEXT,updated_at INTEGER,local_deleted_at INTEGER)")
            it.execSQL("INSERT INTO drive_posts VALUES('xhs:p','xhs','p',100,200)")
            it.version = 9
        }
        DriveUploadStore(context, "old9").use {
            assertEquals(10, it.readableDatabase.version)
            it.readableDatabase.rawQuery("SELECT local_deleted_at,last_written_tags_json,last_written_tags_updated_at FROM drive_posts", null).use { row ->
                assertTrue(row.moveToFirst())
                assertEquals(200L, row.getLong(0))
                assertTrue(row.isNull(1) && row.isNull(2))
            }
            assertEquals(PostTags(), it.writtenTags(key))
        }
    }

    @Test fun deletionUsesOnlySuccessfulSnapshot() {
        val first = body()
        assertEquals(PostTags(), store.writtenTags(key))
        sync.acknowledged(key, first)
        db.execSQL("UPDATE history_records SET tags_updated_at=2")
        db.execSQL("DELETE FROM post_tags")
        assertEquals(PostTags(emptyList(), 2), sync.forWrite(key))
        db.execSQL("DELETE FROM history_records")
        assertEquals(PostTags(listOf("One"), 1), sync.forWrite(key))
        assertEquals(first, body())
        store.markPostLocalDeleted(key, "xhs", "p", 123L)
        store.upsertPostMeta(DrivePostMeta(key, "xhs", "p", title = "updated"))
        assertEquals(123L, store.getPostMeta(key)?.localDeletedAt)
        assertEquals(PostTags(listOf("One"), 1), store.writtenTags(key))
        store.clearPostLocalDeleted(key)
        assertEquals(PostTags(listOf("One"), 1), store.writtenTags(key))
    }

    @Test fun noFirstWriteOrDisabledUploadAndRestartRecoversLostNotification() = runBlocking {
        val sched = scheduler()
        assertEquals(1, sync.scan(sched, enqueue = true)["waiting"])
        known()
        enabled = false
        assertEquals(0, sync.scan(sched, setOf(key), true)["queued"])
        sched.awaitActorIdle()
        assertNull(store.getJob("post:$key"))
        enabled = true
        val restarted = scheduler()
        assertEquals(1, sync.scan(restarted, enqueue = true)["queued"])
        awaitState(DriveJobState.WAITING_WIFI)
        assertEquals("post_tags", store.getJob("post:$key")!!.role)
        assertEquals(0, sync.scan(restarted, enqueue = true)["queued"])
        assertEquals(0, server.requestCount)
        assertEquals(PostTags(), store.writtenTags(key))
    }

    private fun respond(json: String) {
        val bytes = json.toByteArray()
        val md5 = MessageDigest.getInstance("MD5").digest(bytes).joinToString("") { "%02x".format(it) }
        server.enqueue(MockResponse(code = 200, body = """{"files":[{"id":"post1"}]}"""))
        server.enqueue(MockResponse.Builder().code(200).addHeader("Location", server.url("/upload/post1").toString()).build())
        server.enqueue(MockResponse(code = 200, body = """{"id":"post1","md5Checksum":"$md5","size":"${bytes.size}"}"""))
    }

    private fun verifyWrite(json: String) {
        assertEquals("GET", server.takeRequest().method)
        val init = server.takeRequest()
        assertEquals("PATCH", init.method)
        assertEquals("2", JSONObject(init.body!!.utf8()).getJSONObject("appProperties").getString("schema"))
        assertEquals(json, server.takeRequest().body!!.utf8())
    }

    @Test fun editAfterSerializationSchedulesExactlyOneMoreWrite() = runBlocking {
        known()
        val first = body()
        respond(first)
        val sched = scheduler {
            val result = body()
            if (result == first) {
                db.execSQL("UPDATE history_records SET tags_updated_at=2")
                db.execSQL("UPDATE tags SET name='Two'")
                respond(body())
            }
            result
        }
        sched.setWifiOnly(false)
        assertEquals(1, sync.scan(sched, enqueue = true)["queued"])
        awaitState(DriveJobState.DONE)
        awaitState(DriveJobState.DONE)
        verifyWrite(first)
        verifyWrite(body())
        assertEquals(6, server.requestCount)
        assertEquals(PostTags(listOf("Two"), 2), store.writtenTags(key))
        assertEquals(0, sync.scan(sched, enqueue = true)["queued"])
    }

    @Test fun ordinaryWritesReadLatestTagsEvenWithAutoBackupOff() = runBlocking {
        enabled = false
        val sched = scheduler()
        sched.setWifiOnly(false)
        for ((i, reason) in listOf("complete","content_changed","cloud_thumb","backfill","cloud_delete","reconcile").withIndex()) {
            db.execSQL("UPDATE history_records SET tags_updated_at=${i+10}")
            val expected = body()
            respond(expected)
            assertTrue(sched.enqueuePostJson("xhs","p",reason))
            awaitState(DriveJobState.DONE)
            verifyWrite(expected)
            assertEquals(i+10L, store.writtenTags(key).version)
        }
    }

    private val tokens = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "test"
        override suspend fun refreshAccessToken(failedToken: String) = "test"
    }

    @Test fun missingRemoteCannotBeCreatedByTagOnlyJob() = runBlocking {
        server.enqueue(MockResponse(code = 200, body = """{"files":[]}"""))
        val api = DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload"))
        try {
            api.upsertPost(key, body(), "p.json", tokens, updateOnly = true)
            fail("unexpected create")
        } catch (e: DriveApiException) {
            assertEquals("post_missing", e.code)
        }
        assertEquals(1, server.requestCount)
        assertEquals("GET", server.takeRequest().method)
        assertEquals(PostTags(), store.writtenTags(key))
    }

    @Test fun mixedSchemasSurviveFullAndIncrementalCatalogDownloads() = runBlocking {
        var version = 1
        fun file(id: Int) =
            """{"id":"f$id","trashed":false,"size":"120","md5Checksum":"md5_${id}_$version","appProperties":{"kind":"post","postKey":"xhs:$id","schema":"$id"}}"""
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val url = request.url
                val result = when (url.encodedPath) {
                    "/drive/v3/files" -> if (url.queryParameter("q").orEmpty().contains("value='post'"))
                        """{"files":[${file(1)},${file(2)}]}""" else """{"files":[]}"""
                    "/drive/v3/files/f1" -> """{"schema":1,"platform":"xhs","postId":"1","files":[]}"""
                    "/drive/v3/files/f2" -> """{"schema":2,"platform":"xhs","postId":"2","files":[],"tags":["One"],"tagsUpdatedAt":$version}"""
                    "/drive/v3/changes/startPageToken" -> """{"startPageToken":"a"}"""
                    "/drive/v3/changes" -> """{"changes":[{"fileId":"f1","file":${file(1)}},{"fileId":"f2","file":${file(2)}}],"newStartPageToken":"b"}"""
                    else -> return MockResponse(code = 404)
                }
                return MockResponse(code = 200, body = result)
            }
        }
        val catalog = DriveCatalogSyncer(
            DriveApiClient(apiBaseUrl = server.url("/"), uploadBaseUrl = server.url("/upload")),
            tokens, store, SharedPreferencesReconcilePrefs(context.getSharedPreferences("tags", 0)),
        )
        for (mode in listOf("full", "incremental")) {
            val result = catalog.sync()
            assertEquals(mode, result.mode)
            assertEquals(2, result.fetched)
            assertFalse(JSONObject(store.getPostCache("f1")!!.jsonContent).has("tags"))
            val second = JSONObject(store.getPostCache("f2")!!.jsonContent)
            assertEquals(version, second.getInt("tagsUpdatedAt"))
            assertEquals("One", second.getJSONArray("tags").getString(0))
            assertEquals(PostTags(), store.writtenTags(key))
            version++
        }
    }
}
