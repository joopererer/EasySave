package com.james.easysave.transfer

import com.james.easysave.drive.DriveTokenProvider
import kotlinx.coroutines.runBlocking
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class DriveRestoreAuthorizationTest {
    @Test
    fun `one unauthorized response refreshes credentials and a second does not`() = runBlocking {
        val refreshed = mutableListOf<String>()
        val auth = DriveRestoreAuthorization(object : DriveTokenProvider {
            override suspend fun getAccessToken() = "initial"
            override suspend fun refreshAccessToken(failedToken: String): String {
                refreshed.add(failedToken)
                return "new"
            }
        })
        val endpoint = "https://www.googleapis.com/drive/v3/files/id?alt=media".toHttpUrl()
        val request = Request.Builder().url(endpoint).header("Range", "bytes=128-")
        fun unauthorized() = Response.Builder().request(request.build())
            .protocol(Protocol.HTTP_1_1).code(401).message("Unauthorized")
            .body("".toResponseBody()).build()

        auth.authorize(request, endpoint)
        assertEquals("Bearer initial", request.build().header("Authorization"))
        assertTrue(auth.refreshAfterUnauthorized(unauthorized()))
        auth.authorize(request, endpoint)
        assertEquals("Bearer new", request.build().header("Authorization"))
        assertEquals("bytes=128-", request.build().header("Range"))
        unauthorized().use { assertFalse(auth.refreshAfterUnauthorized(it)) }
        assertEquals(listOf("initial"), refreshed)

        val redirect = "https://lh3.googleusercontent.com/content".toHttpUrl()
        assertTrue(DriveRestoreAuthorization.allows(redirect))
        auth.authorize(request.url(redirect), redirect)
        assertNull(request.build().header("Authorization"))
        assertFalse(DriveRestoreAuthorization.allows("https://googleapis.com.example.org/file".toHttpUrl()))
        assertFalse(DriveRestoreAuthorization.allows("http://www.googleapis.com/file".toHttpUrl()))
    }
}
