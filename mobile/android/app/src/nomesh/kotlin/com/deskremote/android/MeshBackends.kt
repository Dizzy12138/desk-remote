package com.deskremote.android

import com.deskremote.core.MeshNodeStatus
import com.deskremote.core.MeshPing
import java.io.File

/**
 * Built without `network/build/deskmesh.aar` (run scripts/build-android-network.sh to embed the node). The app then
 * cannot join the mesh itself; sessions that need it fail with `NETWORK_NOT_READY` and the mesh screen says why.
 */
internal object MeshBackends {
    fun create(): MeshBackend = UnavailableMesh
}

private object UnavailableMesh : MeshBackend {
    private const val MISSING = "此安装包未包含组网组件"

    override val available = false
    override val version = ""

    override fun start(stateDir: File, hostname: String, controlUrl: String, authKey: String?, platform: MeshPlatform) =
        throw UnsupportedOperationException(MISSING)

    override fun login(authKey: String) = throw UnsupportedOperationException(MISSING)

    override fun status() = MeshNodeStatus("Off", error = MISSING)

    override fun ping(address: String, timeoutMs: Int) = MeshPing(direct = false, error = MISSING)

    override fun reconfigure() = Unit

    override fun networkChanged(interfaceName: String?, gateway: String?) = Unit

    override fun stop() = Unit
}
