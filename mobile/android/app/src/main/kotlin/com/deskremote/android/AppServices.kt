package com.deskremote.android

import com.deskremote.core.defaultHttpClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import okhttp3.OkHttpClient

/** Process-wide singletons. */
object AppServices {
    /** One client for the whole app: every OkHttpClient owns a connection pool and dispatcher threads. */
    val http: OkHttpClient by lazy { defaultHttpClient() }

    /**
     * Outlives screens and the ViewModel. For best-effort calls that must not be cancelled with the UI: releasing a
     * session, holding the lease before the app goes behind Moonlight.
     */
    val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
}
