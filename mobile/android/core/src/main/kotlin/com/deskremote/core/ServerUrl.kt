package com.deskremote.core

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/**
 * Validates the control-server address typed by the user. HTTPS is required; plain HTTP is accepted only for
 * local development hosts (loopback and the Android emulator's host alias 10.0.2.2).
 */
object ServerUrl {
    private val devHosts = setOf("localhost", "127.0.0.1", "10.0.2.2", "[::1]", "::1")

    sealed interface Result {
        data class Ok(val url: HttpUrl) : Result
        data class Invalid(val reason: String) : Result
    }

    fun isDevHost(host: String): Boolean = host.lowercase() in devHosts

    fun parse(input: String): Result {
        var text = input.trim().trimEnd('/')
        if (text.isEmpty()) return Result.Invalid("请输入服务器地址")
        if (!text.contains("://")) text = "https://$text"
        val url = text.toHttpUrlOrNull() ?: return Result.Invalid("服务器地址格式无效")
        if (url.scheme == "http" && !isDevHost(url.host)) return Result.Invalid("仅支持 HTTPS 服务器地址")
        if (url.username.isNotEmpty() || url.password.isNotEmpty()) return Result.Invalid("服务器地址不能包含账号信息")
        if (url.query != null || url.fragment != null) return Result.Invalid("服务器地址不能包含查询参数")
        // Keep an optional path prefix (reverse proxy under a sub-path) but always end it with '/'.
        val path = url.encodedPath.trimEnd('/') + "/"
        return Result.Ok(url.newBuilder().encodedPath(path).build())
    }

    fun require(input: String): HttpUrl = when (val result = parse(input)) {
        is Result.Ok -> result.url
        is Result.Invalid -> throw IllegalArgumentException(result.reason)
    }
}
