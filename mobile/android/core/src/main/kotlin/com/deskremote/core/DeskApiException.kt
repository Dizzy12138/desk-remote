package com.deskremote.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

/**
 * An HTTP error answered by the server. Branch on [code] (stable, machine-readable); [message] is the server's
 * Chinese text, fine to show directly. Transport failures are plain [java.io.IOException]s instead.
 */
class DeskApiException(
    val status: Int,
    val code: String,
    message: String,
    val body: JsonObject? = null,
) : Exception(message.ifBlank { "HTTP $status ($code)" }) {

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
    }
}

/** Thrown when a downloaded file does not match the SHA-256 the server announced. */
class ChecksumMismatchException(val expected: String, val actual: String) :
    java.io.IOException("文件校验失败（SHA-256 不一致）")
