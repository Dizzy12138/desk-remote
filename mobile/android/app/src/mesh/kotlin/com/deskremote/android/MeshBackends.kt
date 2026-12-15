package com.deskremote.android

import com.deskremote.core.MeshNodeStatus
import com.deskremote.core.MeshPing
import com.deskremote.network.deskmesh.Deskmesh
import com.deskremote.network.deskmesh.Platform
import java.io.File

/** Built with `network/build/deskmesh.aar` (see app/build.gradle.kts). */
internal object MeshBackends {
    fun create(): MeshBackend = EmbeddedMesh
}

/** Adapter to the gomobile classes generated from mobile/android/network/deskmesh (Java package com.deskremote.network.deskmesh). */
private object EmbeddedMesh : MeshBackend {
    override val available = true

    override val version: String get() = Deskmesh.version()

    override fun start(stateDir: File, hostname: String, controlUrl: String, authKey: String?, platform: MeshPlatform) {
        Deskmesh.start(stateDir.absolutePath, hostname, controlUrl, authKey.orEmpty(), GoPlatform(platform))
    }

    override fun login(authKey: String) = Deskmesh.login(authKey)

    override fun status(): MeshNodeStatus {
        val s = Deskmesh.currentStatus()
        return MeshNodeStatus(
            state = s.state.orEmpty().ifEmpty { "NoState" },
            address = s.address?.takeIf { it.isNotBlank() },
            address6 = s.address6?.takeIf { it.isNotBlank() },
            tags = s.tags.orEmpty().split(',').filter { it.isNotBlank() },
            tunnel = s.tunnel,
            error = s.error?.takeIf { it.isNotBlank() },
        )
    }

    override fun ping(address: String, timeoutMs: Int): MeshPing {
        val r = Deskmesh.ping(address, timeoutMs)
        return MeshPing(
            direct = r.direct,
            endpoint = r.endpoint?.takeIf { it.isNotBlank() },
            relay = r.relay?.takeIf { it.isNotBlank() },
            latencyMs = r.latencyMillis.takeIf { it >= 0 }?.toDouble(),
            error = r.error?.takeIf { it.isNotBlank() },
        )
    }

    override fun reconfigure() = Deskmesh.reconfigure()

    override fun networkChanged(interfaceName: String?, gateway: String?) =
        Deskmesh.networkChanged(interfaceName.orEmpty(), gateway.orEmpty())

    override fun stop() = Deskmesh.stop()
}

/** Called by Go on its own threads (gomobile attaches them to the JVM). */
private class GoPlatform(private val platform: MeshPlatform) : Platform {
    override fun protect(fd: Int): Boolean = platform.protect(fd)

    override fun establish(addresses: String, routes: String, mtu: Int): Int =
        platform.establish(addresses.split(' ').filter { it.isNotBlank() }, routes.split(' ').filter { it.isNotBlank() }, mtu)

    override fun interfaces(): String = platform.interfaces()

    override fun log(line: String) = platform.log(line)
}
