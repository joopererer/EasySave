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
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Task
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import kotlinx.coroutines.suspendCancellableCoroutine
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
 * Manages Sign in with Google (Credential Manager) and drive.file scope authorization
 * (Google Identity Services AuthorizationClient).
 *
 * Security rules:
 * - Only uses Web serverClientId (never any client secret).
 * - Never writes access tokens or refresh tokens to logs, files, or SharedPreferences.
 * - Only stores the signed-in account identifier (email) so background Service calls
 *   can scope AuthorizationRequest to the same Google account.
 */
class DriveAuthManager(private val context: Context) {

    companion object {
        const val SERVER_CLIENT_ID =
            "911704689084-dam8bmq87qtprje90q1jnd43p39upki7.apps.googleusercontent.com"
        const val DRIVE_FILE_SCOPE = "https://www.googleapis.com/auth/drive.file"
        private const val PREFS_NAME = "drive_prototype_prefs"
        private const val KEY_ACCOUNT_EMAIL = "account_email"
        private const val KEY_DISPLAY_NAME = "display_name"
        private const val KEY_HAS_DRIVE_SCOPE = "has_drive_scope"
    }

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun isSignedIn(): Boolean = !getStoredEmail().isNullOrBlank()

    fun getMaskedEmail(): String? = getStoredEmail()?.let { DriveLog.maskEmail(it) }

    fun getDisplayName(): String? = prefs.getString(KEY_DISPLAY_NAME, null)

    fun hasDriveScopeCached(): Boolean = prefs.getBoolean(KEY_HAS_DRIVE_SCOPE, false)

    private fun getStoredEmail(): String? = prefs.getString(KEY_ACCOUNT_EMAIL, null)

    suspend fun signIn(activity: Activity): DriveSignInResult {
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
            prefs.edit()
                .putString(KEY_ACCOUNT_EMAIL, email)
                .putString(KEY_DISPLAY_NAME, displayName)
                .apply()
            val masked = DriveLog.maskEmail(email)
            DriveLog.d("[DRIVE] signIn success account=$masked")
            return DriveSignInResult(maskedEmail = masked, displayName = displayName)
        }

        throw IllegalStateException("Unexpected credential type: ${cred.type}")
    }

    suspend fun signOut() {
        try {
            CredentialManager.create(appContext)
                .clearCredentialState(ClearCredentialStateRequest())
        } catch (t: Throwable) {
            DriveLog.w("[DRIVE] clearCredentialState error=${t.javaClass.simpleName}")
        }
        prefs.edit().clear().apply()
        DriveLog.d("[DRIVE] signed out")
    }

    /**
     * Requests an OAuth 2.0 access token for drive.file.
     * Can be called from either an Activity Context or a Service Context (e.g. TransferService).
     * Never logs or persists the returned token.
     */
    suspend fun authorizeDriveScope(callerContext: Context = appContext): DriveAuthOutcome {
        val builder = AuthorizationRequest.builder()
            .setRequestedScopes(listOf(Scope(DRIVE_FILE_SCOPE)))
        getStoredEmail()?.takeIf { it.isNotBlank() }?.let { email ->
            builder.setAccount(Account(email, "com.google"))
        }
        val request = builder.build()

        val authResult = Identity.getAuthorizationClient(callerContext).authorize(request).awaitTask()
        return if (authResult.hasResolution()) {
            prefs.edit().putBoolean(KEY_HAS_DRIVE_SCOPE, false).apply()
            DriveLog.d("[DRIVE] authorizeDriveScope hasResolution=true")
            DriveAuthOutcome.NeedsResolution(authResult)
        } else {
            val token = authResult.accessToken
            if (token.isNullOrBlank()) {
                throw DriveApiException("needs_auth", "AuthorizationResult had no accessToken")
            }
            prefs.edit().putBoolean(KEY_HAS_DRIVE_SCOPE, true).apply()
            DriveLog.d("[DRIVE] authorizeDriveScope hasResolution=false silent_ok=true")
            DriveAuthOutcome.Authorized(token)
        }
    }

    fun handleAuthorizationIntent(data: Intent?): Boolean {
        if (data == null) return false
        val authResult = Identity.getAuthorizationClient(appContext).getAuthorizationResultFromIntent(data)
        val granted = !authResult.accessToken.isNullOrBlank()
        prefs.edit().putBoolean(KEY_HAS_DRIVE_SCOPE, granted).apply()
        DriveLog.d("[DRIVE] handleAuthorizationIntent granted=$granted")
        return granted
    }

    fun tokenProvider(callerContext: Context = appContext): DriveTokenProvider {
        return object : DriveTokenProvider {
            override suspend fun getAccessToken(): String {
                return when (val outcome = authorizeDriveScope(callerContext)) {
                    is DriveAuthOutcome.Authorized -> outcome.accessToken
                    is DriveAuthOutcome.NeedsResolution -> {
                        throw DriveApiException("needs_auth", "Interactive Drive authorization required", 401)
                    }
                }
            }

            override suspend fun refreshAccessToken(): String {
                return getAccessToken()
            }
        }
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

