package com.deskremote.android

import android.content.Context
import android.net.VpnService
import android.os.Build
import android.util.Log
import com.deskremote.core.ControllerApi
import com.deskremote.core.DeskApiException
import com.deskremote.core.MeshEnrollment
import com.deskremote.core.MeshPing
import com.deskremote.core.MeshStep
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.launch
import java.io.File
import java.io.IOException

/** What the mesh card shows. */
sealed interface MeshUi {
    data object Unknown : MeshUi

    /** The server does not manage a mesh: sessions need none. */
    data object NotManaged : MeshUi

    /** This build has no embedded node (see app/build.gradle.kts). */
    data object Unavailable : MeshUi

    /** Android's VPN consent is missing: the only step the user has to take ("开启安全连接"). */
    data object NeedsConsent : MeshUi

    data object Starting : MeshUi

    data class Running(val address: String) : MeshUi

    /** This controller's tag already has a node on the server, but this phone lost the node's state. */
    data object NodeExists : MeshUi

    data class Failed(val message: String) : MeshUi
}

/**
 * Process-wide owner of the embedded mesh node and its [MeshVpnService].
 *
 * [ensure] replaces the former Tailscale-app flow: it reads the login server and tag (`GET /v1/network/controller`),
 * starts the node from its saved state, and only when the node needs a login gets a one-time pre-auth key
 * (`POST /v1/network/controller`, valid about 280 s) and logs in with it. The server then sees the node's 100.x address
 * under this controller's tag, exactly as it saw the Tailscale app's node before.
 *
 * Node state lives in app-private storage (`files/mesh`, excluded from backups like everything of this app):
 * - Restart, update, sign-out and sign-in with the same account keep the node: no new key, same address.
 * - Signing in to another account or organization gives another controller tag: the old state is discarded and a
 *   new node enrolled ([MeshEnrollment.reusable], [MeshStep.WrongIdentity]).
 * - Uninstall/reinstall wipes the state *and* the installation id, so the next sign-in creates a new controller
 *   with a new tag and enrolls a new node; the old controller (and its node) stays listed under the account's
 *   controllers on the server until removed there.
 * - `NETWORK_NODE_EXISTS` (the tag still has a node but this phone lost its state, e.g. a node enrolled earlier by the
 *   separate Tailscale app) cannot be fixed by the app: the old node must be removed on the server first ([MeshUi.NodeExists]).
 */
object MeshManager {
    private const val TAG = "DeskMesh"
    private const val START_TIMEOUT_MS = 60_000L

    private val backend: MeshBackend = MeshBackends.create()
    private val lock = Mutex()
    private val _state = MutableStateFlow<MeshUi>(MeshUi.Unknown)
    val state: StateFlow<MeshUi> = _state.asStateFlow()

    val available: Boolean get() = backend.available

    @Volatile private var service: MeshVpnService? = null
    @Volatile private var serviceReady = CompletableDeferred<MeshVpnService>()
    @Volatile private var nodeIdentity: String? = null

    /**
     * Brings the node up for [api] and returns the outcome. Suspends up to a minute (the first enrollment); returns at
     * once when the node already runs. Concurrent calls are serialized.
     */
    suspend fun ensure(context: Context, api: ControllerApi): MeshUi = lock.withLock {
        val app = context.applicationContext
        val result = try {
            withContext(Dispatchers.IO) { bringUp(app, api) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: DeskApiException) {
            // The caller handles server errors too (sign-out on CONTROLLER_UNAUTHORIZED etc.).
            _state.value = MeshUi.Failed(e.message ?: e.code)
            throw e
        } catch (e: IOException) {
            _state.value = MeshUi.Failed(app.getString(R.string.error_network))
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "mesh start failed", e)
            MeshUi.Failed(e.message ?: e.javaClass.simpleName)
        }
        // A node that did not come up is not left running (nor its notification); the next call starts afresh.
        if (result is MeshUi.Failed) withContext(Dispatchers.IO) { stopNode(app) }
        _state.value = result
        result
    }

    private suspend fun bringUp(app: Context, api: ControllerApi): MeshUi {
        if (!backend.available) return MeshUi.Unavailable
        if (!io { api.networkStatus() }.managed) return MeshUi.NotManaged
        val identity = io { api.networkIdentity() }
        if (VpnService.prepare(app) != null) return MeshUi.NeedsConsent

        val stateDir = File(app.filesDir, "mesh")
        val identityFile = File(app.filesDir, "mesh-identity")
        val wanted = MeshEnrollment.identity(identity.server, identity.tag)
        if (nodeIdentity != null && nodeIdentity != wanted) stopNode(app)
        val stored = identityFile.takeIf { it.isFile }?.readText()
        if (!MeshEnrollment.reusable(stored, identity.server, identity.tag)) {
            stopNode(app)
            stateDir.deleteRecursively()
            identityFile.writeText(wanted)
        }

        var discarded = false
        var keyUsed = false
        var resumed = false
        val deadline = System.currentTimeMillis() + START_TIMEOUT_MS
        while (System.currentTimeMillis() < deadline) {
            if (nodeIdentity == null) {
                _state.value = MeshUi.Starting
                val svc = startService(app) ?: return MeshUi.Failed("无法启动安全连接服务")
                backend.start(stateDir, MeshEnrollment.hostname(Build.MODEL ?: ""), identity.server, null, svc.platform)
                nodeIdentity = wanted
            }
            when (val step = MeshEnrollment.next(backend.status(), identity.tag)) {
                is MeshStep.Ready -> return MeshUi.Running(step.address)
                is MeshStep.Failed -> return MeshUi.Failed(step.reason)
                MeshStep.NeedsKey -> if (!keyUsed) {
                    keyUsed = true
                    val ticket = try {
                        io { api.networkEnroll() }
                    } catch (e: DeskApiException) {
                        if (e.code == DeskApiException.NETWORK_NODE_EXISTS) {
                            stopNode(app)
                            return MeshUi.NodeExists
                        }
                        throw e
                    }
                    io { backend.login(ticket.key) }
                }
                MeshStep.Resume -> if (!resumed) {
                    resumed = true
                    io { backend.login("") }
                }
                MeshStep.WrongIdentity -> {
                    if (discarded) return MeshUi.Failed("组网节点身份不符")
                    discarded = true
                    stopNode(app)
                    stateDir.deleteRecursively()
                    continue
                }
                MeshStep.Wait -> Unit
            }
            delay(500)
        }
        return MeshUi.Failed(if (keyUsed) "组网服务器未在规定时间内接受本设备" else "安全连接启动超时")
    }

    /** Disco ping to a host's mesh IP through the embedded node. */
    suspend fun ping(address: String, timeoutMs: Int = 3_000): MeshPing = io { backend.ping(address, timeoutMs) }

    /** Rebuilds the VPN interface, e.g. so a newly installed Moonlight is added to the VPN's apps. */
    fun reconfigure() {
        if (nodeIdentity != null) runCatching { backend.reconfigure() }
    }

    /** Stops the node and its VPN (sign-out, or the app left with no session). The node state is kept. */
    suspend fun stop(context: Context) = lock.withLock { withContext(Dispatchers.IO) { stopNode(context.applicationContext) } }

    private fun stopNode(app: Context) {
        if (nodeIdentity != null) {
            runCatching { backend.stop() }
            nodeIdentity = null
        }
        if (service != null) {
            // Forget the instance now: a restart right after must wait for a new one, not reuse the dying one.
            service = null
            serviceReady = CompletableDeferred()
            MeshVpnService.stop(app)
        }
        _state.value = MeshUi.Unknown
    }

    private suspend fun startService(app: Context): MeshVpnService? {
        service?.let { return it }
        try {
            withContext(Dispatchers.Main) { MeshVpnService.start(app) }
        } catch (e: RuntimeException) {
            // Android 12+ refuses to start a foreground service while the app is in the background.
            Log.w(TAG, "cannot start the VPN service: $e")
            return null
        }
        return withTimeoutOrNull(5_000) { serviceReady.await() }
    }

    internal fun attach(svc: MeshVpnService) {
        service = svc
        serviceReady.complete(svc)
    }

    /** The service is going away; with it go protect() and the VPN interface, so the node stops too. */
    internal fun detach(svc: MeshVpnService, after: MeshUi = MeshUi.Unknown) {
        if (service !== svc) return
        service = null
        serviceReady = CompletableDeferred()
        // Off the main thread (onDestroy): stopping the node can take a few seconds.
        AppServices.scope.launch {
            lock.withLock {
                if (service == null && nodeIdentity != null) {
                    runCatching { backend.stop() }
                    nodeIdentity = null
                }
                if (service == null) _state.value = after
            }
        }
    }

    /** The user turned the VPN off in Settings, or another VPN app took over. */
    internal fun revoked(svc: MeshVpnService) = detach(svc, after = MeshUi.NeedsConsent)

    internal fun networkChanged(interfaceName: String?, gateway: String?) {
        if (nodeIdentity != null) runCatching { backend.networkChanged(interfaceName, gateway) }
    }

    private suspend fun <T> io(block: () -> T): T = runInterruptible(Dispatchers.IO) { block() }
}
