package com.deskremote.android

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import com.deskremote.core.DeskJson
import com.deskremote.core.UploadCheckpoint
import kotlinx.serialization.Serializable

/** Server URL, controller key and the in-progress upload checkpoint, encrypted with an Android Keystore key. */
class SecureStore(context: Context) {
    private val prefs: SharedPreferences = run {
        val key = MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
        EncryptedSharedPreferences.create(
            context,
            "desk_secure",
            key,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
    }

    var serverUrl: String?
        get() = prefs.getString(SERVER, null)
        set(value) = prefs.edit { putString(SERVER, value) }

    var controllerKey: String?
        get() = prefs.getString(KEY, null)
        set(value) = prefs.edit { if (value == null) remove(KEY) else putString(KEY, value) }

    var lastAccount: String?
        get() = prefs.getString(ACCOUNT, null)
        set(value) = prefs.edit { putString(ACCOUNT, value) }

    /** Upload checkpoint plus the content URI it belongs to, so a restarted app can resume the same upload. */
    var pendingUpload: PendingUpload?
        get() = prefs.getString(UPLOAD, null)?.let { runCatching { DeskJson.decodeFromString(PendingUpload.serializer(), it) }.getOrNull() }
        set(value) = prefs.edit {
            if (value == null) remove(UPLOAD) else putString(UPLOAD, DeskJson.encodeToString(PendingUpload.serializer(), value))
        }

    fun signOut() = prefs.edit {
        remove(KEY)
        remove(UPLOAD)
    }

    @Serializable
    data class PendingUpload(val uri: String, val lease: String, val uploadId: String, val name: String, val size: Long, val sha256: String) {
        fun checkpoint() = UploadCheckpoint(lease, uploadId, name, size, sha256)
    }

    private companion object {
        const val SERVER = "server_url"
        const val KEY = "controller_key"
        const val ACCOUNT = "last_account"
        const val UPLOAD = "pending_upload"
    }
}
