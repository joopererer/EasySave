package com.james.easysave.drive

import android.content.Context
import android.net.Uri
import com.james.easysave.PresentMediaInfo
import com.james.easysave.transfer.AndroidNetworkCapabilityChecker
import com.james.easysave.transfer.NetworkCapabilityChecker
import com.james.easysave.transfer.TransferService
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.IOException
import java.net.UnknownHostException

/**
 * build 137: starting the app in airplane mode (or on Wi-Fi without internet)
 * used to kill the process. The build 136 crash was an OkHttp
 * UnknownHostException escaping the `DriveUploadChannels` "reconcile" branch:
 * the reconciler only catches DriveApiException, and the coroutine had no
 * handler for a plain IOException.
 *
 * Every startup-stage Drive call is driven here with an offline client (the
 * OkHttp callback delivers an UnknownHostException, the exact type from the
 * crash). The contract the callers rely on: a stage either settles into
 * "nothing to do" without throwing, or surfaces a plain [IOException] that the
 * caller turns into waiting-for-network. No stage may surface any other
 * exception.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [32])
class DriveOfflineStartupTest {

    private val token = object : DriveTokenProvider {
        override suspend fun getAccessToken() = "offline-token"
        override suspend fun refreshAccessToken(failedToken: String) = "offline-token"
    }

    /** Wi-Fi associated + validated caps, but no route to the internet. */
    private val validatedNetwork = object : NetworkCapabilityChecker {
        override fun isDefaultNetworkValidated() = true
    }

    private val noopSink = object : ReconcileJobSink {
        override fun markJobState(
            assetId: String,
            state: DriveJobState,
            reason: String?,
            driveFileId: String?,
            sessionUri: String?,
        ): DriveUploadJob? = null

        override fun kick() {}
    }

    private lateinit var context: Context

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
    }

    @After
    fun tearDown() {
        TransferService.sharedNetworkChecker = null
        DriveUploadChannels::class.java.getDeclaredField("startupReconcileStarted").apply {
            isAccessible = true
        }.setBoolean(DriveUploadChannels, false)
    }

    /**
     * Fails every request the way the crash did: OkHttp hands the interceptor's
     * IOException to `onFailure`, which resumes the suspended caller with it.
     */
    private fun offlineApi(): DriveApiClient = DriveApiClient(
        client = OkHttpClient.Builder()
            .retryOnConnectionFailure(false)
            .addInterceptor { throw UnknownHostException("offline") }
            .build(),
    )

    private fun prefs() = SharedPreferencesReconcilePrefs(
        context.getSharedPreferences("offline_startup_test", Context.MODE_PRIVATE),
    )

    private fun seedDoneJob(store: DriveJobStore) {
        store.upsertJob(
            DriveUploadJob(
                assetId = "xhs:p1#1:main",
                mediaId = "101",
                platform = "xhs",
                postId = "p1",
                itemIndex = 1,
                role = "main",
                fileName = "a.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1_700_000_000_000L,
                expectedSize = 100L,
                state = DriveJobState.DONE,
                driveFileId = "drv_1",
            ),
        )
    }

    private suspend fun captureFailure(block: suspend () -> Unit): Throwable? =
        try {
            block()
            null
        } catch (t: Throwable) {
            t
        }

    private fun assertNetworkFailure(failure: Throwable?) {
        assertTrue("expected IOException, got $failure", failure is IOException)
        assertTrue("expected the OkHttp DNS failure, got $failure", failure is UnknownHostException)
    }

    @Test
    fun `startup reconcile waits while the network is not validated`() {
        TransferService.sharedNetworkChecker = AndroidNetworkCapabilityChecker(context).apply {
            simulatedValidated = false
        }

        DriveUploadChannels.maybeRunStartupReconcile(context)

        val started = DriveUploadChannels::class.java.getDeclaredField("startupReconcileStarted")
            .apply { isAccessible = true }.getBoolean(DriveUploadChannels)
        assertFalse(started)
    }

    @Test
    fun `baseline reconcile without network surfaces IOException and keeps the throttle open`() =
        runBlocking {
            DriveUploadStore(context).use { store ->
                seedDoneJob(store)
                val prefs = prefs()
                val reconciler = DriveChangesReconciler(
                    api = offlineApi(),
                    tokenProvider = token,
                    jobStore = store,
                    scheduler = noopSink,
                    mediaResolver = { null },
                    prefs = prefs,
                    autoBackup = { true },
                )

                assertNetworkFailure(captureFailure { reconciler.reconcile(force = true) })

                // The throttle timestamp is only written on success, so the
                // next foreground / network change retries right away.
                assertEquals(0L, prefs.getLong(DriveChangesReconciler.PREF_LAST_MS, 0L))
                assertNull(prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
            }
        }

    @Test
    fun `incremental reconcile without network surfaces IOException instead of re-baselining`() =
        runBlocking {
            DriveUploadStore(context).use { store ->
                seedDoneJob(store)
                val prefs = prefs()
                prefs.putLong(DriveChangesReconciler.PREF_EPOCH, DriveChangesReconciler.RECONCILE_EPOCH)
                prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
                val reconciler = DriveChangesReconciler(
                    api = offlineApi(),
                    tokenProvider = token,
                    jobStore = store,
                    scheduler = noopSink,
                    mediaResolver = { null },
                    prefs = prefs,
                    autoBackup = { true },
                )

                // Only an expired page token falls back to a baseline; a dead
                // network must surface as-is so the caller waits for it.
                assertNetworkFailure(captureFailure { reconciler.reconcile(force = false) })
                assertEquals("tok_0", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
            }
        }

    @Test
    fun `full catalog sync without network surfaces IOException`() = runBlocking {
        DriveUploadStore(context).use { store ->
            val syncer = DriveCatalogSyncer(offlineApi(), token, store, prefs())

            assertNetworkFailure(captureFailure { syncer.sync(forceFull = true) })
        }
    }

    @Test
    fun `incremental catalog sync without network surfaces IOException`() = runBlocking {
        DriveUploadStore(context).use { store ->
            val prefs = prefs()
            prefs.putLong(DriveCatalogSyncer.PREF_CATALOG_CACHE_SEEDED, 1L)
            prefs.putString(DriveChangesReconciler.PREF_START_PAGE_TOKEN, "tok_0")
            store.upsertPostCache(
                DriveCachedPost(driveFileId = "drv_post", postKey = "xhs:p1", jsonContent = "{}", fetchedAt = 1L),
            )
            val syncer = DriveCatalogSyncer(offlineApi(), token, store, prefs)

            assertNetworkFailure(captureFailure { syncer.sync() })
            assertEquals("tok_0", prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN))
        }
    }

    @Test
    fun `cloud thumbnail backfill without network reports nothing uploaded`() = runBlocking {
        DriveUploadStore(context).use { store ->
            seedDoneJob(store)
            val thumbs = DriveCloudThumbnails(
                context,
                store,
                offlineApi(),
                token,
                validatedNetwork,
                { "offline-test" },
                { false },
                resolveLocal = { PresentMediaInfo(Uri.parse("content://media/1"), 10L, "image/jpeg", "a.jpg") },
            )

            assertFalse(thumbs.backfillOne {})

            // No binding was written, so the next online pass uploads it.
            assertNull(
                context.getSharedPreferences("drive_cloud_thumbnails", Context.MODE_PRIVATE)
                    .getString("offline-test/xhs:p1#1:main/drv_1", null),
            )
        }
    }

    @Test
    fun `cloud thumbnail load without network returns a placeholder`() = runBlocking {
        DriveUploadStore(context).use { store ->
            val state = context.getSharedPreferences("drive_cloud_thumbnails", Context.MODE_PRIVATE)
            state.edit().putString("offline-test/xhs:p1#1:main/drv_1", "drv_1").commit()
            val thumbs = DriveCloudThumbnails(
                context,
                store,
                offlineApi(),
                token,
                validatedNetwork,
                { "offline-test" },
                { false },
            )

            // Both the thumb file download and the thumbnailLink fallback fail;
            // neither may escape and the binding must survive (not a 404).
            assertNull(thumbs.load("xhs:p1#1:main", "drv_1"))
            assertEquals("drv_1", state.getString("offline-test/xhs:p1#1:main/drv_1", null))
        }
    }

    @Test
    fun `layout migration without network reports failure instead of throwing`() = runBlocking {
        DriveUploadStore(context).use { store ->
            // The first folder lookup fails; the maintenance loop retries later.
            assertFalse(DriveLayoutMigration(offlineApi(), token, store).run())
        }
    }
}
