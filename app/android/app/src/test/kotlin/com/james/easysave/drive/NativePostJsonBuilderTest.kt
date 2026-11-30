package com.james.easysave.drive

import com.james.easysave.transfer.Direction
import com.james.easysave.transfer.JobCategory
import com.james.easysave.transfer.JobState
import com.james.easysave.transfer.TransferJob
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * build 110: the posts JSON is generated natively from drive_upload.db
 * (backed-up files incl. their Drive file id + MD5), the acked post metadata and
 * transfer.db, so it works with no Flutter engine alive.
 */
class NativePostJsonBuilderTest {

    private class FakeJobStore(private val jobs: MutableList<DriveUploadJob>) : DriveJobStore {
        override fun upsertJob(job: DriveUploadJob) {
            jobs.removeAll { it.assetId == job.assetId }
            jobs.add(job)
        }

        override fun getJob(assetId: String): DriveUploadJob? = jobs.firstOrNull { it.assetId == assetId }
        override fun getAllJobs(): List<DriveUploadJob> = jobs.toList()
        override fun deleteJob(assetId: String) {
            jobs.removeAll { it.assetId == assetId }
        }

        override fun clearCompletedJobs(): Int = 0
        override fun clearAllJobs() = jobs.clear()
    }

    private class FakePostMetaStore : DrivePostMetaStore {
        val map = LinkedHashMap<String, DrivePostMeta>()
        override fun upsertPostMeta(meta: DrivePostMeta) {
            map[meta.postKey] = meta
        }

        override fun getPostMeta(postKey: String): DrivePostMeta? = map[postKey]
    }

    private fun mediaJob(
        assetId: String,
        itemIndex: Int,
        role: String,
        state: DriveJobState = DriveJobState.DONE,
        driveFileId: String? = "drv_$assetId",
        md5: String? = "md5_$assetId",
    ): DriveUploadJob = DriveUploadJob(
        assetId = assetId,
        mediaId = "7$itemIndex",
        platform = "xhs",
        postId = "p1",
        itemIndex = itemIndex,
        role = role,
        fileName = "f$itemIndex.jpg",
        mimeType = if (role == "xmp") "application/rdf+xml" else "image/jpeg",
        downloadedAt = 1_700_000_000_000L,
        expectedSize = 100L * itemIndex,
        state = state,
        driveFileId = driveFileId,
        md5 = md5,
    )

    @Test
    fun `builds the post json from backed up files and acked metadata`() {
        val jobs = mutableListOf<DriveUploadJob>(
            mediaJob("xhs:p1#2:main", 2, "main"),
            // Not done yet -> must not appear.
            mediaJob("xhs:p1#3:main", 3, "main", state = DriveJobState.UPLOADING, driveFileId = null),
            mediaJob("xhs:p1#1:xmp", 1, "xmp"),
            mediaJob("xhs:p1#1:main", 1, "main"),
        )
        val meta = FakePostMetaStore()
        meta.upsertPostMeta(
            DrivePostMeta(
                postKey = "xhs:p1",
                platform = "xhs",
                postId = "p1",
                sourceUrl = "https://www.xiaohongshu.com/explore/p1",
                title = "标题",
                author = "作者",
                aiLabel = "AI 生成",
                aiLabelSource = "platform",
                downloadedAt = 1_700_000_500_000L,
            ),
        )
        val builder = NativePostJsonBuilder(FakeJobStore(jobs), meta)

        val json = JSONObject(builder.build("xhs", "p1")!!)

        assertEquals(1, json.getInt("schema"))
        assertEquals("xhs", json.getString("platform"))
        assertEquals("p1", json.getString("postId"))
        assertEquals("https://www.xiaohongshu.com/explore/p1", json.getString("sourceUrl"))
        assertEquals("标题", json.getString("title"))
        assertEquals("作者", json.getJSONObject("author").getString("name"))
        assertEquals(1_700_000_500_000L, json.getLong("downloadedAt"))
        assertEquals("AI 生成", json.getString("aiLabel"))
        assertEquals("platform", json.getString("aiLabelSource"))

        val files = json.getJSONArray("files")
        assertEquals(3, files.length())
        // itemIndex asc, then main -> live_video -> xmp.
        assertEquals("main", files.getJSONObject(0).getString("role"))
        assertEquals(1, files.getJSONObject(0).getInt("itemIndex"))
        assertEquals("xmp", files.getJSONObject(1).getString("role"))
        assertEquals("main", files.getJSONObject(2).getString("role"))
        assertEquals(2, files.getJSONObject(2).getInt("itemIndex"))
        assertEquals("drv_xhs:p1#1:main", files.getJSONObject(0).getString("driveFileId"))
        assertEquals("md5_xhs:p1#1:main", files.getJSONObject(0).getString("md5"))
        assertEquals(100L, files.getJSONObject(0).getLong("size"))
        assertEquals("image/jpeg", files.getJSONObject(0).getString("mime"))
    }

    @Test
    fun `falls back to transfer db facts when no ack metadata is stored`() {
        val jobs = mutableListOf<DriveUploadJob>(mediaJob("xhs:p1#1:main", 1, "main"))
        val builder = NativePostJsonBuilder(
            FakeJobStore(jobs),
            FakePostMetaStore(),
            transferJobsProvider = {
                listOf(
                    TransferJob(
                        jobId = "j1",
                        direction = Direction.DOWNLOAD,
                        state = JobState.DONE,
                        category = JobCategory.IMAGE,
                        createdAt = 1_650_000_000_000L,
                        updatedAt = 1_650_000_000_000L,
                        platform = "xhs",
                        postId = "p1",
                        itemIndex = 1,
                        title = "t1.jpg",
                        fileSize = 100L,
                        md5 = "md5_t",
                    ),
                )
            },
        )

        val json = JSONObject(builder.build("xhs", "p1")!!)

        assertEquals(1_650_000_000_000L, json.getLong("downloadedAt"))
        assertEquals("t1.jpg", json.getString("title"))
        assertEquals(false, json.has("sourceUrl"))
        assertEquals(false, json.has("author"))
        assertEquals(1, json.getJSONArray("files").length())
    }

    @Test
    fun `returns null when nothing of the post is backed up`() {
        val jobs = mutableListOf<DriveUploadJob>(
            mediaJob("xhs:p1#1:main", 1, "main", state = DriveJobState.FAILED, driveFileId = null),
        )
        val builder = NativePostJsonBuilder(FakeJobStore(jobs), FakePostMetaStore())
        assertNull(builder.build("xhs", "p1"))
        assertNull(builder.build("xhs", "unknown"))
    }
}
