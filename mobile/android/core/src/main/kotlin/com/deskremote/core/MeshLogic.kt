package com.deskremote.core

import kotlinx.coroutines.delay
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.NetworkInterface

/**
 * The embedded mesh node of the app (mobile/android/network, a direct-only tsnet node behind the app's VpnService).
 * This file holds its platform-free decisions so they are unit-tested here; the app module wires them to the node.
 */

/** `deskmesh.Status` of the Go binding. [state] is the ipn.State name, or `Off` when no node runs. */
data class MeshNodeStatus(
    val state: String,
    val address: String? = null,
    val address6: String? = null,
    val tags: List<String> = emptyList(),
    val tunnel: Boolean = false,
    val error: String? = null,
)

/** What to do next while bringing the node up (see [MeshEnrollment.next]). */
sealed interface MeshStep {
    /** Still starting, or waiting for the control server or the VPN interface: poll again. */
    data object Wait : MeshStep

    /** The node has no (valid) login: get a one-time key from `POST /v1/network/controller` and log in. */
    data object NeedsKey : MeshStep

    /** Logged in but stopped (WantRunning off): re-apply the preferences without a new key. */
    data object Resume : MeshStep

    /** The state belongs to another controller (another account or organization): discard it and enroll. */
    data object WrongIdentity : MeshStep

    /** Running with its VPN interface up; the server sees this node at [address]. */
    data class Ready(val address: String) : MeshStep

    data class Failed(val reason: String) : MeshStep
}

object MeshEnrollment {
    /**
     * Decides the next step from a node status. [expectedTag] is the controller's ACL tag from
     * `GET /v1/network/controller` (blank when unknown).
     *
     * A running node whose tags do not include [expectedTag] belongs to another controller and is discarded. A node
     * without any tags is kept: discarding it could never help, because this controller's tag would still be held by
     * it on the server (`NETWORK_NODE_EXISTS`).
     */
    fun next(status: MeshNodeStatus, expectedTag: String?): MeshStep = when (status.state) {
        "NeedsLogin" -> MeshStep.NeedsKey
        "Stopped" -> MeshStep.Resume
        "NeedsMachineAuth" -> MeshStep.Failed("组网服务器要求管理员批准本设备")
        "Off" -> MeshStep.Failed(status.error ?: "组网组件未运行")
        "Running" -> when {
            !expectedTag.isNullOrBlank() && status.tags.isNotEmpty() && expectedTag !in status.tags -> MeshStep.WrongIdentity
            status.tunnel && !status.address.isNullOrBlank() -> MeshStep.Ready(status.address)
            !status.tunnel && !status.error.isNullOrBlank() -> MeshStep.Failed(status.error)
            else -> MeshStep.Wait
        }
        else -> MeshStep.Wait
    }

    /** The identity a node state directory belongs to: login server and controller tag. */
    fun identity(server: String, tag: String): String = "${server.trim().trimEnd('/')}\n${tag.trim()}"

    /** True when the state saved for [stored] may be reused for this login server and tag. */
    fun reusable(stored: String?, server: String, tag: String): Boolean = stored?.trim() == identity(server, tag)

    /** A hostname for the node: "desk-android-<model>", lower-case letters, digits and dashes, at most 63 chars. */
    fun hostname(model: String): String {
        val cleaned = model.lowercase().replace(Regex("[^a-z0-9]+"), "-").trim('-')
        return ("desk-android-" + cleaned.ifEmpty { "phone" }).take(63).trimEnd('-')
    }
}

/** `deskmesh.PingResult`: a disco ping to the host's mesh IP, the equivalent of `tailscale ping`. */
data class MeshPing(
    val direct: Boolean,
    val endpoint: String? = null,
    val relay: String? = null,
    val latencyMs: Double? = null,
    val error: String? = null,
)

sealed interface PathVerdict {
    /** The pong came straight back over the peer's UDP endpoint. */
    data class Direct(val path: StreamPath, val latencyMs: Double?) : PathVerdict

    /** The pong came over a relay. Never expected from the direct-only node; the session must not go on. */
    data class Relayed(val relay: String) : PathVerdict

    /** No usable pong (timeout, not yet connected): nothing is known about the path. */
    data class Unknown(val reason: String?) : PathVerdict
}

object MeshPath {
    fun verdict(ping: MeshPing): PathVerdict {
        if (!ping.relay.isNullOrBlank()) return PathVerdict.Relayed(ping.relay)
        val host = ping.endpoint?.let(::endpointHost)
        if (!ping.direct || host == null) return PathVerdict.Unknown(ping.error)
        val latency = ping.latencyMs?.takeIf { it >= 0 }
        return PathVerdict.Direct(if (isLan(host)) StreamPath.LOCAL else StreamPath.DIRECT, latency)
    }

    /**
     * Pings until a direct pong or a relay shows up, at most [attempts] times with [pause] ms in between. While NAT
     * traversal converges the first pings may time out, like `tailscale ping --c 5` on the desktop.
     */
    suspend fun awaitDirect(attempts: Int = 5, pause: Long = 400, ping: suspend () -> MeshPing): PathVerdict {
        require(attempts >= 1)
        var last: PathVerdict = PathVerdict.Unknown(null)
        repeat(attempts) { attempt ->
            last = verdict(ping())
            if (last !is PathVerdict.Unknown) return last
            if (attempt < attempts - 1) delay(pause)
        }
        return last
    }

    /** The numeric host of "1.2.3.4:41641" or "[2001:db8::1]:41641"; null for anything else. */
    internal fun endpointHost(endpoint: String): InetAddress? {
        val host = when {
            endpoint.startsWith("[") -> endpoint.substringAfter('[').substringBefore(']', "")
            else -> endpoint.substringBeforeLast(':', "")
        }
        val port = endpoint.substringAfterLast(':').toIntOrNull()
        if (host.isEmpty() || port == null || port !in 1..65535) return null
        val numeric = if (':' in host) host.all { it.isLetterOrDigit() || it == ':' || it == '.' }
        else host.matches(Regex("^\\d{1,3}(\\.\\d{1,3}){3}$"))
        if (!numeric) return null
        // A numeric literal never triggers a DNS lookup.
        val address = runCatching { InetAddress.getByName(host) }.getOrNull() ?: return null
        return address.takeUnless { it.isAnyLocalAddress }
    }

    /** RFC 1918, link-local and IPv6 unique-local endpoints: both devices are on the same local network. */
    internal fun isLan(address: InetAddress): Boolean = when (address) {
        is Inet4Address -> address.isSiteLocalAddress || address.isLinkLocalAddress
        is Inet6Address -> address.isLinkLocalAddress || (address.address[0].toInt() and 0xfe) == 0xfc
        else -> false
    }
}

/**
 * Interface list for the node (`Platform.interfaces` in the Go binding): Android denies apps the netlink socket Go's
 * net.Interfaces needs, so the app enumerates with java.net.NetworkInterface. One interface per line:
 * `name index mtu flags addr/bits...` with flags a comma list of up, loopback, multicast, p2p (or `-`).
 */
object MeshInterfaces {
    data class Entry(
        val name: String,
        val index: Int,
        val mtu: Int,
        val up: Boolean,
        val loopback: Boolean,
        val multicast: Boolean,
        val pointToPoint: Boolean,
        val addresses: List<Pair<InetAddress, Int>>,
    )

    fun format(entries: List<Entry>): String = entries.filter { it.name.isNotBlank() && ' ' !in it.name }.joinToString("\n") { e ->
        val flags = listOfNotNull("up".takeIf { e.up }, "loopback".takeIf { e.loopback },
            "multicast".takeIf { e.multicast }, "p2p".takeIf { e.pointToPoint }).joinToString(",").ifEmpty { "-" }
        val addresses = e.addresses.map { (address, bits) ->
            val text = address.hostAddress.substringBefore('%') // drop the IPv6 scope
            "$text/$bits"
        }
        (listOf(e.name, e.index.toString(), maxOf(e.mtu, 0).toString(), flags) + addresses).joinToString(" ")
    }

    /** The current interfaces of this machine; an empty string when Java cannot list them either. */
    fun current(): String = try {
        val entries = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().map { nif ->
            Entry(
                name = nif.name,
                index = nif.index,
                mtu = runCatching { nif.mtu }.getOrDefault(0),
                up = runCatching { nif.isUp }.getOrDefault(false),
                loopback = runCatching { nif.isLoopback }.getOrDefault(false),
                multicast = runCatching { nif.supportsMulticast() }.getOrDefault(false),
                pointToPoint = runCatching { nif.isPointToPoint }.getOrDefault(false),
                addresses = nif.interfaceAddresses.mapNotNull { a -> a.address?.let { it to a.networkPrefixLength.toInt() } },
            )
        }
        format(entries)
    } catch (e: Exception) {
        ""
    }
}

/**
 * Picks the physical network the node should use, as the Tailscale app does: internet-capable and not a VPN,
 * preferring validated, then with DNS servers, then not metered (Wi-Fi over mobile data).
 */
object MeshNetworks {
    data class Candidate<T>(
        val value: T,
        val internet: Boolean,
        val notVpn: Boolean,
        val validated: Boolean,
        val hasDns: Boolean,
        val notMetered: Boolean,
    )

    fun <T> pick(candidates: List<Candidate<T>>): T? {
        fun pick(validated: Boolean, dns: Boolean): T? {
            val matching = candidates.filter { it.internet && it.notVpn && (!validated || it.validated) && (!dns || it.hasDns) }
            return (matching.firstOrNull { it.notMetered } ?: matching.firstOrNull())?.value
        }
        return pick(validated = true, dns = true) ?: pick(validated = true, dns = false)
            ?: pick(validated = false, dns = true) ?: pick(validated = false, dns = false)
    }
}
