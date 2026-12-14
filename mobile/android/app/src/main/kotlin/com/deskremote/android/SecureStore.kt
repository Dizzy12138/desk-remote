package com.deskremote.android

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import com.deskremote.core.AccountClient
import java.security.KeyStore

/**
 * Server URL, controller key and installation id, encrypted with an Android Keystore key.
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

    /**
     * Random id of this installation, sent to `/v1/me/mobile-controller` so this phone keeps its own controller:
     * signing in on another phone or the web no longer signs this one out. Created on first use and kept across
     * sign-outs (a reinstall, or a lost Keystore, starts a new one). Never part of a backup.
     */
    val installationId: String
        @Synchronized get() = values.get(INSTALLATION)?.takeIf { AccountClient.INSTALLATION_ID.matches(it) }
            ?: AccountClient.newInstallationId().also { values.put(INSTALLATION, it) }

    init {
        // Relay upload checkpoints of older versions: the relay is gone, nothing can resume them.
        values.put(LEGACY_UPLOAD, null)
    }

    fun signOut() {
        values.put(KEY, null)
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
        const val LEGACY_UPLOAD = "pending_upload"
        const val INSTALLATION = "installation_id"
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
