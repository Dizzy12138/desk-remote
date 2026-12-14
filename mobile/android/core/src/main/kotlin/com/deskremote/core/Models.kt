package com.deskremote.core

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject

/** Shared JSON configuration: tolerant of fields added by newer servers, omits unset optional fields. */
val DeskJson: Json = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    encodeDefaults = false
    coerceInputValues = true
}

// ---------------------------------------------------------------- account

/** `GET /v1/auth/options` */
@Serializable
data class AuthOptions(
    val allowSelfSignup: Boolean = false,
    val emailPassword: Boolean = true,
    val phonePassword: Boolean = true,
    val smsEnabled: Boolean = false,
    val smsProvider: String = "disabled",
)

/** Body of `POST /v1/auth/direct/login`. Either [password] or [smsCode] is required. */
@Serializable
data class DirectLoginRequest(
    val account: String,
    val password: String? = null,
    val smsCode: String? = null,
    val totp: String? = null,
    val organization: String? = null,
)

@Serializable
data class AccountUser(
    val id: String,
    val email: String? = null,
    val phone: String? = null,
    val name: String = "",
    val role: String = "member",
)

@Serializable
data class AccountOrganization(val id: String, val name: String = "", val slug: String = "")

/** Response of `POST /v1/auth/direct/login`; the session itself is the `desk_session` cookie. */
@Serializable
data class LoginResult(
    val csrf: String,
    val restricted: Boolean = false,
    val user: AccountUser,
    val organization: AccountOrganization,
)

/** Organization choice returned with 409 `MULTIPLE_ORGANIZATIONS`. */
@Serializable
data class OrganizationChoice(val slug: String, val name: String = "")

/**
 * Body of `POST /v1/me/mobile-controller`. [installationId] is generated once per app installation, so each phone
 * has its own controller and signing in on another phone (or the web) does not sign this one out.
 */
@Serializable
data class MobileControllerRequest(val installationId: String? = null, val deviceName: String? = null)

/**
 * `POST /v1/me/mobile-controller`: this installation's personal controller key (rotated on every call for the same
 * installation; other installations keep theirs).
 */
@Serializable
data class MobileController(val id: String, val name: String = "", val key: String, val installationId: String? = null)

// ---------------------------------------------------------------- devices and sessions

@Serializable
data class Display(
    val index: Int = 0,
    val name: String = "",
    val width: Int = 0,
    val height: Int = 0,
    val primary: Boolean = false,
)

/** One entry of `GET /v1/devices`. */
@Serializable
data class Device(
    val id: String,
    val code: String? = null,
    val name: String = "",
    val lastSeen: Long? = null,
    val networkReady: Boolean = false,
    /** `ready` | `unavailable` | `offline` */
    val status: String = "offline",
    val statusDetail: String? = null,
    val statusReason: String? = null,
    val occupied: Boolean = false,
    val unattended: Boolean = false,
    val displays: List<Display> = emptyList(),
) {
    val isReady: Boolean get() = status == "ready"
}

/**
 * What this session supports. Sessions are direct-only (`directOnly: true`, `relayAllowed: false`): the server
 * never relays the clipboard or files, and this release advertises no privacy screen, input blocking or locking.
 */
@Serializable
data class Capabilities(
    val directOnly: Boolean = true,
    val relayAllowed: Boolean = false,
    val clipboard: Boolean = false,
    val fileTransfer: Boolean = false,
    val maxFileTransferMb: Long = 50,
    val privacyScreen: Boolean = false,
    val blockInput: Boolean = false,
    val remoteLock: Boolean = false,
    val lockOnEnd: Boolean = false,
) {
    /** Any host-side session control (privacy screen, input blocking, locking) is available. */
    val anyControl: Boolean get() = privacyScreen || blockInput || remoteLock || lockOnEnd
}

/** Host-side session controls; the server always returns all three. */
@Serializable
data class Controls(
    val privacyScreen: Boolean = false,
    val blockInput: Boolean = false,
    val lockOnEnd: Boolean = false,
)

/** Partial update for `PUT /v1/sessions/:id/controls`: only non-null fields are sent. */
@Serializable
data class ControlsUpdate(
    val privacyScreen: Boolean? = null,
    val blockInput: Boolean? = null,
    val lockOnEnd: Boolean? = null,
) {
    val isEmpty: Boolean get() = privacyScreen == null && blockInput == null && lockOnEnd == null
}

@Serializable
data class StreamProfile(
    val tier: String,
    val width: Int,
    val height: Int,
    val fps: Int,
    val codec: String,
    val bitrateKbps: Int,
)

@Serializable
data class StreamSize(val width: Int = 1920, val height: Int = 1080)

/** The server's profile ladder. Its `relay` ladder is always empty (direct-only) and is not read. */
@Serializable
data class StreamLadder(
    val direct: List<StreamProfile> = emptyList(),
)

/**
 * Server stream negotiation (`server/src/services/stream.mjs`). The server still sends a zero-value `relay`
 * placeholder for old decoders; it is ignored.
 */
@Serializable
data class StreamNegotiation(
    val quality: String = "auto",
    val codec: String = "h264",
    val source: StreamSize = StreamSize(),
    val direct: StreamProfile,
    val ladder: StreamLadder = StreamLadder(),
)

/**
 * Session as returned by `POST /v1/devices/:id/session`, `POST /v1/direct-session` and `GET /v1/sessions/:id`.
 * `state` is `pending` (waiting for the host to confirm) or `active`.
 */
@Serializable
data class SessionState(
    val lease: String,
    val state: String,
    val expires: Long? = null,
    /** Mesh address of the host (active sessions). */
    val address: String? = null,
    /** PIN the host pre-accepts (desktop Moonlight flow). Mobile Moonlight generates its own; see pairing-pin. */
    val pin: String? = null,
    @SerialName("deviceID") val deviceId: String? = null,
    val displayIndex: Int = 0,
    val displays: List<Display> = emptyList(),
    val capabilities: Capabilities = Capabilities(),
    val stream: StreamNegotiation? = null,
    val controls: Controls? = null,
    val streamPath: String? = null,
    /** Peer-to-peer file endpoint on the host's mesh address; `null` = no file transfer in this session. */
    val p2p: P2pEndpoint? = null,
) {
    val isActive: Boolean get() = state == "active"
    val isPending: Boolean get() = state == "pending"
}

@Serializable
data class StartSessionRequest(val displayIndex: Int? = null, val quality: String? = null)

@Serializable
data class DirectSessionRequest(
    val code: String,
    /** SHA-256 hex of the trimmed connection password: the plain password never leaves the device. */
    val passwordHash: String,
    val displayIndex: Int? = null,
    val quality: String? = null,
)

@Serializable
data class ControlsResult(val ok: Boolean = true, val controls: Controls)

@Serializable
data class StreamReport(
    val path: String,
    val tier: String? = null,
    val latencyMs: Double? = null,
    val quality: String? = null,
)

@Serializable
data class StreamReportResult(
    val ok: Boolean = true,
    val path: String,
    val profile: StreamProfile,
    val stream: StreamNegotiation,
)

// ---------------------------------------------------------------- peer-to-peer files

/**
 * `p2p` of an active session: the host listens on `http://<address>:<port>` (mesh address only) and accepts
 * `Authorization: Bearer <token>` for this session.
 */
@Serializable
data class P2pEndpoint(val address: String, val port: Int = P2pFileClient.DEFAULT_PORT, val token: String) {
    override fun toString(): String = "P2pEndpoint(address=$address, port=$port, token=***)"
}

/** Body of `POST /v1/sessions/:id/p2p-files`. */
@Serializable
data class P2pFileRecord(val fileId: String, val name: String, val size: Long, val sha256: String, val stage: String) {
    companion object {
        const val DELIVERED = "delivered"
    }
}

/** `PUT /v1/p2p/files/:fileId` answer once the host verified the whole file. */
@Serializable
data class P2pUploadResult(val complete: Boolean = false, val sha256: String? = null)

/**
 * `update` event of the controller event stream (`GET /v1/controller/events`): `file-offered` (the host offers a
 * file over the mesh) and `file-delivered`. Other types (from older hosts) are ignored.
 */
@Serializable
data class SessionUpdate(
    val type: String,
    val fileId: String? = null,
    val name: String? = null,
    val size: Long? = null,
    val sha256: String? = null,
    val direction: String? = null,
    val via: String? = null,
) {
    /** The file this update is about, when it carries every field a transfer needs. */
    val file: OfferedFile?
        get() {
            val id = fileId ?: return null
            val n = name ?: return null
            val s = size ?: return null
            return OfferedFile(id, n, s, sha256?.lowercase())
        }

    val isFromHost: Boolean get() = direction == null || direction == HOST_TO_CONTROLLER

    companion object {
        const val FILE_OFFERED = "file-offered"
        const val FILE_DELIVERED = "file-delivered"
        const val HOST_TO_CONTROLLER = "host-to-controller"
    }
}

/** A host file the controller should fetch over the mesh (`file-offered`). */
data class OfferedFile(val fileId: String, val name: String, val size: Long, val sha256: String?)

// ---------------------------------------------------------------- network enrollment

/** `GET /v1/network` */
@Serializable
data class NetworkStatus(val managed: Boolean = false)

/** `GET /v1/network/controller`: login server and this controller's ACL tag. */
@Serializable
data class NetworkIdentity(val server: String, val tag: String = "")

/** `POST /v1/network/controller`: login (control) server plus a one-time pre-auth key. */
@Serializable
data class NetworkTicket(val server: String, val key: String)

@Serializable
data class OkResult(val ok: Boolean = true)

/** Server error body: `{ code, message, ...extra }`. */
@Serializable
data class ErrorBody(val code: String = "UNKNOWN", val message: String = "", val offset: Long? = null)

internal typealias RawJson = JsonObject

@Serializable
data class RenewRequest(val holdSeconds: Int)
