package com.james.easysave.drive

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import com.james.easysave.PresentMediaInfo
import com.james.easysave.transfer.NetworkCapabilityChecker
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [32])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DriveThumbnailEncodingTest {
    @get:Rule val folder = TemporaryFolder()
    private val token = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "test-token"
        override suspend fun refreshAccessToken(failedToken: String) = "test-token"
    }

    @Test
    fun `403 on thumb and expired thumbnail link fall back without forwarding OAuth`() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        val requests = mutableListOf<String>()
        val api = DriveApiClient(client = OkHttpClient.Builder().addInterceptor { chain ->
            val request = chain.request()
            val step = request.url.pathSegments.last()
            requests.add(step)
            if (request.url.host == "lh3.googleusercontent.com") {
                assertEquals(null, request.header("Authorization"))
            }
            val metadata = step == "media-id"
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .code(if (metadata) 200 else 403).message("test")
                .body((if (metadata) """{"thumbnailLink":"https://lh3.googleusercontent.com/expired"}""" else "").toResponseBody())
                .build()
        }.build())
        DriveUploadStore(context).use { store ->
            val thumbs = DriveCloudThumbnails(
                context, store, api, token, object : NetworkCapabilityChecker {
                    override fun isDefaultNetworkValidated() = true
                },
                { "expired-test" }, { false },
            )
            context.getSharedPreferences("drive_cloud_thumbnails", 0).edit()
                .putString("expired-test/xhs:expired#1:main/media-id", "thumb-id").commit()
            assertEquals(null, thumbs.load("xhs:expired#1:main", "media-id"))
            assertEquals(listOf("thumb-id", "media-id", "expired"), requests)
        }
    }

    @Test
    fun `backfill uploads a thumbnail once across repeated passes`() = runBlocking {
        val context = RuntimeEnvironment.getApplication()
        val image = folder.newFile("original.jpg")
        val original = Bitmap.createBitmap(640, 480, Bitmap.Config.ARGB_8888)
        try {
            image.outputStream().use { assertTrue(original.compress(Bitmap.CompressFormat.JPEG, 90, it)) }
        } finally {
            original.recycle()
        }
        var lookups = 0
        var uploads = 0
        val api = DriveApiClient(client = OkHttpClient.Builder().addInterceptor { chain ->
            val request = chain.request()
            val response = Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .code(200).message("test")
            val payload = when (request.method) {
                "POST" -> {
                    response.header("Location", "https://www.googleapis.com/upload/session/thumbnail")
                    "{}"
                }
                "PUT" -> {
                    uploads++
                    val buffer = Buffer()
                    request.body!!.writeTo(buffer)
                    val bytes = buffer.readByteString()
                    """{"id":"new-thumb","size":"${bytes.size}","md5Checksum":"${bytes.md5().hex()}"}"""
                }
                else -> {
                    val query = request.url.queryParameter("q").orEmpty()
                    if ("assetId" in query) {
                        lookups++
                        """{"files":[]}"""
                    } else {
                        val name = query.substringAfter("name='").substringBefore("'")
                        """{"files":[{"id":"folder-$name"}]}"""
                    }
                }
            }
            response.body(payload.toResponseBody()).build()
        }.build())
        val job = DriveUploadJob(
            assetId = "xhs:dedup#1:main", mediaId = "1", platform = "xhs",
            postId = "dedup", itemIndex = 1, role = "main", fileName = "a.jpg",
            mimeType = "image/jpeg", downloadedAt = 1L, expectedSize = 100L,
            state = DriveJobState.DONE, driveFileId = "media-id",
        )
        DriveUploadStore(context).use { store ->
            store.upsertJob(job)
            val network = object : NetworkCapabilityChecker {
                override fun isDefaultNetworkValidated() = true
            }
            val thumbs = DriveCloudThumbnails(
                context, store, api, token, network, { "dedup-test" }, { false },
                resolveLocal = { PresentMediaInfo(Uri.fromFile(image), image.length(), "image/jpeg", "a.jpg") },
            )
            var completed = 0
            assertTrue(thumbs.backfillOne { completed++ })
            assertEquals(false, thumbs.backfillOne { completed++ })
            assertEquals("new-thumb", thumbs.uploadedThumbId(job))
            assertEquals(1, completed)
            assertEquals(1, lookups)
            assertEquals(1, uploads)
        }
    }

    @Test
    fun `encoded JPEG preserves aspect ratio at 420 pixels`() {
        val source = Bitmap.createBitmap(800, 600, Bitmap.Config.ARGB_8888)
        try {
            val output = folder.newFile("encoded.jpg")
            assertTrue(DriveCloudThumbnails.writeJpeg(source, output))
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(output.path, bounds)
            assertEquals("image/jpeg", bounds.outMimeType)
            assertEquals(420, bounds.outWidth)
            assertEquals(315, bounds.outHeight)
        } finally {
            source.recycle()
        }
    }
}
