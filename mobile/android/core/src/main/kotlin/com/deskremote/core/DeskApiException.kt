package com.deskremote.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

/**
 * An HTTP error answered by the server. Branch on [code] (stable, machine-readable); [message] is plain Chinese text
 * that is always fine to show: the server's own message, with guidance added for the direct-only errors, or a
 * readable fallback by status. A bare `HTTP <status> (<CODE>)` is never the whole message. The server's original
 * text stays in [serverMessage]. Transport failures are plain [java.io.IOException]s instead.
 */
class DeskApiException(
    val status: Int,
    val code: String,
    /** The message exactly as the server sent it (may be blank). */
    val serverMessage: String,
    val body: JsonObject? = null,
) : Exception(describe(status, code, serverMessage)) {

    /** Retrying the same request later may succeed (server overload, rate limit, gateway errors). */
    val isTransient: Boolean get() = status == 429 || status == 408 || status >= 500

    /** `offset` from 409 `UPLOAD_OFFSET_MISMATCH`. */
    val offset: Long? get() = body?.get("offset")?.jsonPrimitive?.longOrNull

    /** Organizations returned with 409 `MULTIPLE_ORGANIZATIONS`. */
    val organizations: List<OrganizationChoice>
        get() = (body?.get("organizations") as? JsonArray)?.mapNotNull { item ->
            val obj = item as? JsonObject ?: return@mapNotNull null
            val slug = obj["slug"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            OrganizationChoice(slug, obj["name"]?.jsonPrimitive?.contentOrNull ?: slug)
        } ?: emptyList()

    override fun toString(): String = "DeskApiException($status $code: $message)"

    companion object Codes {
        const val SESSION_EXPIRED = "SESSION_EXPIRED"
        const val SESSION_REJECTED = "SESSION_REJECTED"
        const val SESSION_DISCONNECTED = "SESSION_DISCONNECTED"
        const val CONSENT_TIMEOUT = "CONSENT_TIMEOUT"
        const val UPLOAD_OFFSET_MISMATCH = "UPLOAD_OFFSET_MISMATCH"
        const val UPLOAD_NOT_FOUND = "UPLOAD_NOT_FOUND"
        const val TOTP_REQUIRED = "TOTP_REQUIRED"
        const val MULTIPLE_ORGANIZATIONS = "MULTIPLE_ORGANIZATIONS"
        const val TOTP_ENROLLMENT_REQUIRED = "TOTP_ENROLLMENT_REQUIRED"
        const val NETWORK_NOT_READY = "NETWORK_NOT_READY"
        const val NETWORK_NODE_EXISTS = "NETWORK_NODE_EXISTS"
        const val PAIRING_NOT_PENDING = "PAIRING_NOT_PENDING"
        const val CONTROLLER_UNAUTHORIZED = "CONTROLLER_UNAUTHORIZED"
        const val CONTROLLER_DISABLED = "CONTROLLER_DISABLED"
        /** The session could not use a direct peer path; the server ended it. */
        const val DIRECT_REQUIRED = "DIRECT_REQUIRED"
        /** A retired relay route (server clipboard, uploads, downloads, relay fallback). */
        const val RELAY_DISABLED = "RELAY_DISABLED"

        /** What to try when two devices cannot connect directly. Shared with file-transfer failures. */
        const val DIRECT_GUIDANCE = "Desk Remote 只在两台设备之间直接连接，服务器不中转画面、文件或剪贴板。请依次尝试：" +
            "① 确认双方设备都已开机、在线并已登录；② 切换网络（例如改用手机热点）后重新连接；" +
            "③ 在公司或学校网络中，请联系 IT 放行 UDP 出站连接。"

        private val RAW_FALLBACK = Regex("^(HTTP \\d+( \\([A-Z0-9_]+\\))?|请求失败（HTTP \\d+）)$")

        /** The text shown for an error: never only a status line. */
        fun describe(status: Int, code: String, serverMessage: String): String {
            val text = serverMessage.trim().takeUnless { it.isEmpty() || RAW_FALLBACK.matches(it) }
            return when (code) {
                DIRECT_REQUIRED -> (text ?: "未能建立设备直连，本次连接已结束。") + "\n" + DIRECT_GUIDANCE
                RELAY_DISABLED -> "此功能需要设备直连，服务器不再中转文件或剪贴板。请把双方更新到最新版本后重新连接。\n" + DIRECT_GUIDANCE
                else -> text ?: fallback(status, code)
            }
        }

        private fun fallback(status: Int, code: String): String {
            val plain = when {
                status == 400 -> "请求内容无效，请检查输入后重试"
                status == 401 -> "登录已失效，请重新登录"
                status == 402 -> "账号的服务已到期，请联系管理员续费"
                status == 403 -> "没有权限执行此操作"
                status == 404 -> "要访问的内容不存在或已结束"
                status == 408 -> "请求超时，请检查网络后重试"
                status == 409 -> "操作与当前状态冲突，请刷新后重试"
                status == 410 -> "此功能已停用，请更新应用"
                status == 413 -> "内容过大，无法发送"
                status == 426 -> "应用版本过低，请更新到最新版本"
                status == 429 -> "请求过于频繁，请稍后再试"
                status in 500..599 -> "服务暂时不可用，请稍后再试"
                else -> "操作失败，请稍后重试"
            }
            return "$plain（错误码：$code）"
        }
    }
}

/** Thrown when a downloaded file does not match the SHA-256 the server announced. */
class ChecksumMismatchException(val expected: String, val actual: String) :
    java.io.IOException("文件校验失败（SHA-256 不一致）")
