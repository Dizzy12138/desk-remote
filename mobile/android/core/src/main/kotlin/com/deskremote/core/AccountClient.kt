package com.deskremote.core

import kotlinx.serialization.Serializable
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.OkHttpClient

/** Minimal in-memory cookie jar; the account session only lives for the sign-in → provision exchange. */
class MemoryCookieJar : CookieJar {
    private val cookies = mutableListOf<Cookie>()

    @Synchronized
    override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
        for (cookie in cookies) {
            this.cookies.removeAll { it.name == cookie.name && it.domain == cookie.domain && it.path == cookie.path }
            if (cookie.expiresAt > System.currentTimeMillis()) this.cookies += cookie
        }
    }

    @Synchronized
    override fun loadForRequest(url: HttpUrl): List<Cookie> {
        val now = System.currentTimeMillis()
        this.cookies.removeAll { it.expiresAt <= now }
        return this.cookies.filter { it.matches(url) }
    }

    @Synchronized
    fun clear() = cookies.clear()

    @Synchronized
    fun names(): List<String> = cookies.map { it.name }
}

/**
 * Signs a person in with account + password (or SMS code) and turns that browser-style session into a personal
 * controller key.
 *
 * The server authenticates people only with the `desk_session` cookie (plus the `x-desk-csrf` header on
 * state-changing requests); there is no user bearer token. So this client keeps a cookie jar for the duration of
 * the sign-in, calls `POST /v1/me/mobile-controller` with this installation's id (which creates or rotates this
 * installation's own controller), and from then on the app only uses the returned controller key as a bearer.
 */
class AccountClient(
    baseUrl: HttpUrl,
    httpClient: OkHttpClient = defaultHttpClient(),
    userAgent: String = DEFAULT_USER_AGENT,
) {
    val cookies = MemoryCookieJar()
    private var csrf: String? = null
    private val http = HttpCore(baseUrl, httpClient.newBuilder().cookieJar(cookies).build(), userAgent) { emptyMap() }

    fun options(): AuthOptions = http.execute(http.request("GET", "v1/auth/options"), AuthOptions.serializer())

    /** Sends a 6-digit login code to [phone] (`503 SMS_NOT_CONFIGURED` when the server has no SMS channel). */
    fun sendLoginSms(phone: String) {
        http.execute(
            http.request("POST", "v1/auth/sms/send", http.jsonBody(SmsSend.serializer(), SmsSend(phone, "login"))),
            OkResult.serializer(),
        )
    }

    /**
     * `POST /v1/auth/direct/login`. Errors worth handling in the UI:
     * - 401 `TOTP_REQUIRED` → ask for the two-factor code and call again with [DirectLoginRequest.totp];
     * - 409 `MULTIPLE_ORGANIZATIONS` → let the user choose from [DeskApiException.organizations];
     * - 401 `BAD_LOGIN` / `BAD_SMS_CODE` / `BAD_TOTP`, 423 `ACCOUNT_LOCKED`, 404 `ACCOUNT_NOT_FOUND`.
     */
    fun login(request: DirectLoginRequest): LoginResult {
        val result = http.execute(
            http.request("POST", "v1/auth/direct/login", http.jsonBody(DirectLoginRequest.serializer(), request)),
            LoginResult.serializer(),
        )
        csrf = result.csrf
        return result
    }

    /**
     * Provisions (or rotates) this installation's personal controller key. Must follow [login]. With
     * [installationId] only this installation's previous key is replaced, so other phones and the web stay signed
     * in; without it (older servers ignore the body) the person's single shared mobile key is rotated.
     * 403 `TOTP_ENROLLMENT_REQUIRED` when the organization requires two-factor authentication that the person has
     * not enrolled yet (do that on the web console first); 403 `CONTROLLER_DISABLED` when an administrator disabled
     * this installation's controller.
     */
    fun provisionMobileController(installationId: String? = null, deviceName: String? = null): MobileController {
        val token = csrf ?: throw IllegalStateException("login() first")
        require(installationId == null || INSTALLATION_ID.matches(installationId)) { "无效的安装标识" }
        val body = http.jsonBody(
            MobileControllerRequest.serializer(),
            MobileControllerRequest(installationId, deviceName?.trim()?.take(60)?.takeIf { it.isNotEmpty() }),
        )
        return http.execute(
            http.request("POST", "v1/me/mobile-controller", body, headers = mapOf("x-desk-csrf" to token)),
            MobileController.serializer(),
        )
    }

    /** Ends the cookie session (the controller key stays valid). Best effort. */
    fun logout() {
        val token = csrf ?: return
        runCatching {
            http.execute(http.request("POST", "v1/auth/logout", headers = mapOf("x-desk-csrf" to token)), OkResult.serializer())
        }
        csrf = null
        cookies.clear()
    }

    @Serializable
    private data class SmsSend(val phone: String, val purpose: String)

    companion object {
        const val DEFAULT_USER_AGENT = "DeskRemote-Android/1.0"

        /** Server pattern for installation ids (8–128 of `A-Z a-z 0-9 . _ : -`). */
        val INSTALLATION_ID = Regex("^[A-Za-z0-9._:-]{8,128}$")

        /** A fresh installation id: generate once per installation and keep it. */
        fun newInstallationId(): String = "android-" + java.util.UUID.randomUUID().toString()
    }
}
