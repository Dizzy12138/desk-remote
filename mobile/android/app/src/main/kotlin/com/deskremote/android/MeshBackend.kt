package com.deskremote.android

import com.deskremote.core.MeshNodeStatus
import com.deskremote.core.MeshPing
import java.io.File

/** What the node needs from Android; implemented by [MeshVpnService]. */
interface MeshPlatform {
    /** `VpnService.protect`: keeps a socket of the node out of the VPN. */
    fun protect(fd: Int): Boolean

    /** Builds the VPN interface ([addresses] and [routes] as CIDRs) and returns the detached TUN descriptor. */
    fun establish(addresses: List<String>, routes: List<String>, mtu: Int): Int

    /** Network interfaces in the format of `MeshInterfaces.format`. */
    fun interfaces(): String

    fun log(line: String)
}

/**
 * The embedded node (Go, `mobile/android/network/deskmesh`). Two implementations: `src/mesh` uses the AAR built by
 * `scripts/build-android-network.sh`, `src/nomesh` is a stub for builds without it ([available] is false).
 * All calls block; call them off the main thread.
 */
interface MeshBackend {
    val available: Boolean

    /** Version stamp of the embedded tailscale, ending in `-deskremote-direct-only`; empty for the stub. */
    val version: String

    fun start(stateDir: File, hostname: String, controlUrl: String, authKey: String?, platform: MeshPlatform)

    /** Logs in with a one-time pre-auth key; an empty key only resumes a stopped node. */
    fun login(authKey: String)

    fun status(): MeshNodeStatus

    /** Disco ping to a peer's mesh IP: the equivalent of `tailscale ping`. */
    fun ping(address: String, timeoutMs: Int): MeshPing

    /** Rebuilds the VPN interface with the current addresses (e.g. Moonlight was installed meanwhile). */
    fun reconfigure()

    fun networkChanged(interfaceName: String?, gateway: String?)

    fun stop()
}
