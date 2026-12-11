package com.deskremote.android

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import com.deskremote.core.DeskJson
import com.deskremote.core.UploadCheckpoint
import kotlinx.serialization.Serializable
import java.security.KeyStore

/**
 * Server URL, controller key and the in-progress upload checkpoint, encrypted with an Android Keystore key.
 *
 * The Keystore is unreliable on some devices (corrupted key after an OS update or restore, vendor bugs): opening or
 * decrypting can throw. Then the encrypted file and its master key are deleted and recreated once (the user signs
 * in again); if the Keystore still fails, values are kept in memory only. Secrets are never written in plain text.
 */
class SecureStore(context: Context) {
    private val values: Values = open(context.applicationContext)

    /** False when the Keystore is unusable and nothing survives an app restart. */
    val persistent: Boolean get() = values is Prefs

    var serverUrl: String?
        get() = values.get(SERVER)
        set(value) = values.put(SERVER, value)

    var controllerKey: String?
        get() = values.get(KEY)
        set(value) = values.put(KEY, value)

    var lastAccount: String?
        get() = values.get(ACCOUNT)
        set(value) = values.put(ACCOUNT, value)

    /** Upload checkpoint plus the content URI it belongs to, so a restarted app can resume the same upload. */
    var pendingUpload: PendingUpload?
        get() = values.get(UPLOAD)?.let { runCatching { DeskJson.decodeFromString(PendingUpload.serializer(), it) }.getOrNull() }
        set(value) = values.put(UPLOAD, value?.let { DeskJson.encodeToString(PendingUpload.serializer(), it) })

    fun signOut() {
        values.put(KEY, null)
        values.put(UPLOAD, null)
    }

    @Serializable
    data class PendingUpload(val uri: String, val lease: String, val uploadId: String, val name: String, val size: Long, val sha256: String) {
        fun checkpoint() = UploadCheckpoint(lease, uploadId, name, size, sha256)
    }

    private interface Values {
        fun get(key: String): String?
        fun put(key: String, value: String?)
    }

    private class Prefs(private val prefs: SharedPreferences) : Values {
        // A value that no longer decrypts reads as absent instead of crashing the app.
        override fun get(key: String): String? = runCatching { prefs.getString(key, null) }.getOrNull()

        override fun put(key: String, value: String?) {
            runCatching {
                val editor = prefs.edit()
                if (value == null) editor.remove(key) else editor.putString(key, value)
                editor.apply()
            }
        }
    }

    private class Memory : Values {
        private val map = java.util.concurrent.ConcurrentHashMap<String, String>()
        override fun get(key: String): String? = map[key]
        override fun put(key: String, value: String?) {
            if (value == null) map.remove(key) else map[key] = value
        }
    }

    private companion object {
        const val FILE = "desk_secure"
        const val SERVER = "server_url"
        const val KEY = "controller_key"
        const val ACCOUNT = "last_account"
        const val UPLOAD = "pending_upload"
        /** MasterKey.DEFAULT_MASTER_KEY_ALIAS (the alias MasterKey.Builder uses without an explicit one). */
        const val MASTER_KEY_ALIAS = "_androidx_security_master_key_"

        fun open(context: Context): Values {
            try {
                return Prefs(create(context))
            } catch (e: Exception) {
                reset(context)
            }
            return try {
                Prefs(create(context))
            } catch (e: Exception) {
                Memory()
            }
        }

        fun create(context: Context): SharedPreferences {
            val key = MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
            return EncryptedSharedPreferences.create(
                context,
                FILE,
                key,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
            )
        }

        /** Drops the unreadable file and its master key so both can be recreated. */
        fun reset(context: Context) {
            runCatching { context.deleteSharedPreferences(FILE) }
            runCatching {
                KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(MASTER_KEY_ALIAS)
            }
        }
    }
}
