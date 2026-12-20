package com.james.easysave.drive

import android.accounts.Account
import android.app.Activity
import android.content.Context
import android.content.Intent
import androidx.credentials.ClearCredentialStateRequest
import androidx.credentials.CredentialManager
import androidx.credentials.CustomCredential
import androidx.credentials.GetCredentialRequest
import androidx.credentials.exceptions.GetCredentialException
import com.google.android.gms.auth.GoogleAuthUtil
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Task
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

sealed interface DriveAuthOutcome {
    data class Authorized(val accessToken: String) : DriveAuthOutcome
    data class NeedsResolution(val result: AuthorizationResult) : DriveAuthOutcome
}

data class DriveSignInResult(
    val maskedEmail: String,
    val displayName: String?,
)

/**
 * Pure-memory access token cache (never persisted to disk).
 * Refreshes when within [refreshMarginMs] of expiry (default 5 minutes) or explicitly invalidated.
 */
class DriveTokenCache(
    private val ttlMs: Long = DEFAULT_TTL_MS,
    private val refreshMarginMs: Long = DEFAULT_REFRESH_MARGIN_MS,
    private val clockMs: () -> Long = System::currentTimeMillis,
) {
    companion object {
        const val DEFAULT_TTL_MS = 3600_000L // 1 hour
        const val DEFAULT_REFRESH_MARGIN_MS = 5 * 60_000L // 5 minutes
    }

    private var token: String? = null
    private var expiresAtMs: Long = 0L

    @Synchronized
    fun peek(): String? = token

    @Synchronized
    fun getIfValid(): String? {
        val current = token ?: return null
        val now = clockMs()
        if (now + refreshMarginMs >= expiresAtMs) {
            return null
        }
        return current
    }

    @Synchronized
    fun put(accessToken: String) {
        token = accessToken
        expiresAtMs = clockMs() + ttlMs
    }

    @Synchronized
    fun invalidate() {
        token = null
        expiresAtMs = 0L
    }
}

/**
 * Singleton authentication & authorization manager for Google Drive.
 *
 * Security rules:
 * - Only uses Web serverClientId (never any client secret).
 * - Access tokens are cached ONLY in memory ([DriveTokenCache]); never written to logs, files, or SharedPreferences.
 * - Only stores account state (email, displayName, hasDriveScope, needsReauth) in SharedPreferences.
 */
class DriveAuthManager private constructor(context: Context) {

    companion object {
        const val SERVER_CLIENT_ID =
            "911704689084-dam8bmq87qtprje90q1jnd43p39upki7.apps.googleusercontent.com"
        const val DRIVE_FILE_SCOPE = "https://www.googleapis.com/auth/drive.file"
        private const val PREFS_NAME = "drive_prototype_prefs"
        private const val KEY_ACCOUNT_EMAIL = "account_email"
        private const val KEY_DISPLAY_NAME = "display_name"
        private const val KEY_HAS_DRIVE_SCOPE = "has_drive_scope"
        private const val KEY_NEEDS_REAUTH = "needs_reauth"

        @Volatile
        private var instance: DriveAuthManager? = null

        fun getInstance(context: Context): DriveAuthManager {
            return instance ?: synchronized(this) {
                instance ?: DriveAuthManager(context.applicationContext).also { instance = it }
            }
        }
    }

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val tokenCache = DriveTokenCache()
    internal val playbackEpoch = java.util.concurrent.atomic.AtomicLong()

    private val refreshMutex = Mutex()

    fun isSignedIn(): Boolean = !getStoredEmail().isNullOrBlank()

    internal fun thumbnailAccountKey(): String? = getStoredEmail()?.let { email ->
        java.security.MessageDigest.getInstance("SHA-256")
            .digest(email.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    fun getMaskedEmail(): String? = getStoredEmail()?.let { DriveLog.maskEmail(it) }

    fun getDisplayName(): String? = prefs.getString(KEY_DISPLAY_NAME, null)

    fun hasDriveScopeCached(): Boolean = prefs.getBoolean(KEY_HAS_DRIVE_SCOPE, false)

    fun needsReauth(): Boolean = prefs.getBoolean(KEY_NEEDS_REAUTH, false)

    private fun getStoredEmail(): String? = prefs.getString(KEY_ACCOUNT_EMAIL, null)

    private fun markNeedsReauth(needed: Boolean) {
        prefs.edit().putBoolean(KEY_NEEDS_REAUTH, needed).apply()
    }

    suspend fun signIn(activity: Activity): DriveSignInResult {
        playbackEpoch.incrementAndGet()
        val googleIdOption = GetGoogleIdOption.Builder()
            .setFilterByAuthorizedAccounts(false)
            .setServerClientId(SERVER_CLIENT_ID)
            .setAutoSelectEnabled(false)
            .build()

        val request = GetCredentialRequest.Builder()
            .addCredentialOption(googleIdOption)
            .build()

        val credentialManager = CredentialManager.create(activity)
        val result = try {
            credentialManager.getCredential(activity, request)
        } catch (e: GetCredentialException) {
            DriveLog.w("[DRIVE] signIn failed type=${e.type}")
            throw e
        }

        val cred = result.credential
        if (cred is CustomCredential &&
            cred.type == GoogleIdTokenCredential.TYPE_GOOGLE_ID_TOKEN_CREDENTIAL
        ) {
            val googleCred = GoogleIdTokenCredential.createFrom(cred.data)
            val email = googleCred.id
            val displayName = googleCred.displayName
            val switched = email != getStoredEmail()
            tokenCache.invalidate()
            prefs.edit()
                .putString(KEY_ACCOUNT_EMAIL, email)
                .putString(KEY_DISPLAY_NAME, displayName)
                .putBoolean(KEY_NEEDS_REAUTH, false)
                .apply()
            if (switched) clearPlaybackCache()
            val masked = DriveLog.maskEmail(email)
            DriveLog.d("[DRIVE] signIn success account=$masked")
            return DriveSignInResult(maskedEmail = masked, displayName = displayName)
        }

        throw IllegalStateException("Unexpected credential type: ${cred.type}")
    }

    /**
     * Local sign-out only: clears Credential Manager state, in-memory token cache, and local prefs.
     */
    suspend fun signOutOnly() {
        playbackEpoch.incrementAndGet()
        tokenCache.invalidate()
        try {
            CredentialManager.create(appContext)
                .clearCredentialState(ClearCredentialStateRequest())
        } catch (t: Throwable) {
            DriveLog.w("[DRIVE] clearCredentialState error=${t.javaClass.simpleName}")
        }
        prefs.edit().clear().apply()
        clearPlaybackCache()
        DriveLog.d("[DRIVE] signed out (local only)")
    }

    private suspend fun clearPlaybackCache() = kotlinx.coroutines.withContext(
        kotlinx.coroutines.Dispatchers.IO + kotlinx.coroutines.NonCancellable
    ) {
        if (!com.james.easysave.playback.PlaybackCache.get(appContext).clear()) {
            DriveLog.w("[PLAYBACK] event=cache clear_failed")
        }
    }

    /**
     * Disconnects and revokes Drive OAuth access via Google's OAuth2 revocation endpoint,
     * then clears local state. Existing backed-up files on Google Drive are NOT deleted.
     */
    suspend fun disconnectAndRevoke(callerContext: Context = appContext) {
        try {
            val token = tokenCache.getIfValid() ?: when (val outcome = authorizeDriveScope(callerContext)) {
                is DriveAuthOutcome.Authorized -> outcome.accessToken
                is DriveAuthOutcome.NeedsResolution -> null
            }
            if (!token.isNullOrBlank()) {
                val formBody = FormBody.Builder()
                    .add("token", token)
                    .build()
                val req = Request.Builder()
                    .url("https://oauth2.googleapis.com/revoke")
                    .post(formBody)
                    .build()
                val startMs = System.currentTimeMillis()
                OkHttpClient().newCall(req).execute().use { resp ->
                    val elapsedMs = System.currentTimeMillis() - startMs
                    DriveLog.http("oauth_revoke", "oauth2.googleapis.com", resp.code, 0L, elapsedMs)
                }
            }
        } catch (t: Throwable) {
            DriveLog.w("[DRIVE] revokeAccess error=${t.javaClass.simpleName}")
        }
        signOutOnly()
    }

    /**
     * Requests an OAuth 2.0 access token for drive.file via GIS AuthorizationClient.
     * Updates the in-memory [DriveTokenCache] on success and marks [needsReauth] when resolution is required.
     */
    suspend fun authorizeDriveScope(
        callerContext: Context = appContext,
        forceClearToken: Boolean = false,
    ): DriveAuthOutcome {
        if (forceClearToken) {
            val stale = tokenCache.peek()
            tokenCache.invalidate()
            if (!stale.isNullOrBlank()) {
                clearTokenFromPlayServices(stale)
            }
        }
        val epoch = playbackEpoch.get()
        val builder = AuthorizationRequest.builder()
            .setRequestedScopes(listOf(Scope(DRIVE_FILE_SCOPE)))
        getStoredEmail()?.takeIf { it.isNotBlank() }?.let { email ->
            builder.setAccount(Account(email, "com.google"))
        }
        val request = builder.build()

        val authResult = Identity.getAuthorizationClient(callerContext).authorize(request).awaitTask()
        if (epoch != playbackEpoch.get()) {
            throw DriveApiException("needs_auth", "账号已变更")
        }
        return if (authResult.hasResolution()) {
            tokenCache.invalidate()
            prefs.edit()
                .putBoolean(KEY_HAS_DRIVE_SCOPE, false)
                .putBoolean(KEY_NEEDS_REAUTH, true)
                .apply()
            DriveLog.d("[DRIVE] authorizeDriveScope hasResolution=true")
            DriveAuthOutcome.NeedsResolution(authResult)
        } else {
            val token = authResult.accessToken
            if (token.isNullOrBlank()) {
                tokenCache.invalidate()
                markNeedsReauth(true)
                throw DriveApiException("needs_auth", "授权已失效，请重新授权")
            }
            tokenCache.put(token)
            prefs.edit()
                .putBoolean(KEY_HAS_DRIVE_SCOPE, true)
                .putBoolean(KEY_NEEDS_REAUTH, false)
                .apply()
            DriveLog.d("[DRIVE] authorizeDriveScope hasResolution=false silent_ok=true")
            DriveAuthOutcome.Authorized(token)
        }
    }

    fun handleAuthorizationIntent(data: Intent?): Boolean {
        if (data == null) return false
        val authResult = Identity.getAuthorizationClient(appContext).getAuthorizationResultFromIntent(data)
        val token = authResult.accessToken
        val granted = !token.isNullOrBlank()
        if (granted) {
            tokenCache.put(token!!)
            prefs.edit()
                .putBoolean(KEY_HAS_DRIVE_SCOPE, true)
                .putBoolean(KEY_NEEDS_REAUTH, false)
                .apply()
        } else {
            tokenCache.invalidate()
            prefs.edit()
                .putBoolean(KEY_HAS_DRIVE_SCOPE, false)
                .putBoolean(KEY_NEEDS_REAUTH, true)
                .apply()
        }
        DriveLog.d("[DRIVE] handleAuthorizationIntent granted=$granted")
        return granted
    }

    suspend fun clearTokenFromPlayServices(token: String) {
        if (token.isBlank()) return
        try {
            withContext(Dispatchers.IO) {
                GoogleAuthUtil.clearToken(appContext, token)
            }
            DriveLog.d("[DRIVE] clearToken success")
        } catch (t: Throwable) {
            DriveLog.w("[DRIVE] clearToken error=${t.javaClass.simpleName}")
        }
    }

    fun tokenProvider(callerContext: Context = appContext, checkAccess: () -> Unit = {}): DriveTokenProvider {
        return CachedDriveTokenProvider(
            cache = tokenCache,
            refreshMutex = refreshMutex,
            fetcher = {
                checkAccess()
                when (val outcome = authorizeDriveScope(callerContext)) {
                    is DriveAuthOutcome.Authorized -> outcome.accessToken
                    is DriveAuthOutcome.NeedsResolution -> {
                        throw DriveApiException("needs_auth", "需要重新授权", 401)
                    }
                }
            },
            clearToken = { failedToken ->
                checkAccess()
                clearTokenFromPlayServices(failedToken)
            },
            onReauthRequired = { markNeedsReauth(true) },
        )
    }

    private suspend fun <T> Task<T>.awaitTask(): T = suspendCancellableCoroutine { cont ->
        addOnSuccessListener { res ->
            if (cont.isActive) cont.resume(res)
        }
        addOnFailureListener { ex ->
            if (cont.isActive) cont.resumeWithException(ex)
        }
    }
}

class CachedDriveTokenProvider(
    private val cache: DriveTokenCache,
    private val refreshMutex: Mutex = Mutex(),
    private val fetcher: suspend () -> String,
    private val clearToken: (suspend (String) -> Unit)? = null,
    private val onReauthRequired: (() -> Unit)? = null,
) : DriveTokenProvider {

    override suspend fun getAccessToken(): String {
        cache.getIfValid()?.let { return it }
        return refreshMutex.withLock {
            cache.getIfValid()?.let { return@withLock it }
            try {
                val fresh = fetcher()
                cache.put(fresh)
                fresh
            } catch (e: DriveApiException) {
                if (e.code == "needs_auth") onReauthRequired?.invoke()
                throw e
            }
        }
    }

    override suspend fun refreshAccessToken(failedToken: String): String {
        return refreshMutex.withLock {
            cache.invalidate()
            try {
                if (failedToken.isNotBlank()) {
                    clearToken?.invoke(failedToken)
                }
                val fresh = fetcher()
                cache.put(fresh)
                fresh
            } catch (e: DriveApiException) {
                if (e.code == "needs_auth") onReauthRequired?.invoke()
                throw e
            }
        }
    }
}
