package com.deskremote.android

import android.app.Application
import android.net.Uri
import android.os.Build
import android.os.Environment
import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.deskremote.core.AccountClient
import com.deskremote.core.CancelledException
import com.deskremote.core.ControllerApi
import com.deskremote.core.ControllerSessionBackend
import com.deskremote.core.Controls
import com.deskremote.core.ControlsUpdate
import com.deskremote.core.DeskApiException
import com.deskremote.core.Device
import com.deskremote.core.DirectLoginRequest
import com.deskremote.core.DirectTransferException
import com.deskremote.core.LinkQuality
import com.deskremote.core.MeshPath
import com.deskremote.core.OrganizationChoice
import com.deskremote.core.ControllerEvents
import com.deskremote.core.DownloadProgress
import com.deskremote.core.FileTransfers
import com.deskremote.core.OfferedFile
import com.deskremote.core.PartFiles
import com.deskremote.core.PathVerdict
import com.deskremote.core.SessionUpdate
import com.deskremote.core.ServerUrl
import com.deskremote.core.SessionEnd
import com.deskremote.core.SessionEndedException
import com.deskremote.core.SessionLifecycle
import com.deskremote.core.SessionState
import com.deskremote.core.StreamAdvisor
import com.deskremote.core.StreamPath
import com.deskremote.core.StreamProfile
import com.deskremote.core.StreamProfiles
import com.deskremote.core.StreamReport
import com.deskremote.core.UploadProgress
import okhttp3.HttpUrl
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.SerializationException
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket

enum class Screen { Login, Devices, Code, Mesh, Waiting, Session }

/** A file this phone sends to the host, always peer-to-peer over the mesh. */
sealed interface UploadUi {
    data class Hashing(val name: String, val fraction: Float) : UploadUi
    data class Sending(val name: String, val fraction: Float, val sent: Long, val total: Long) : UploadUi
    data class Retrying(val name: String, val attempt: Int) : UploadUi
    data class Done(val name: String) : UploadUi
    data class Failed(val name: String, val message: String) : UploadUi
}

/** Files the host sends to this phone (peer-to-peer `file-offered`). */
sealed interface DownloadUi {
    data class Receiving(val name: String, val fraction: Float?, val received: Long) : DownloadUi
    data class Done(val name: String, val path: String) : DownloadUi
    data class Failed(val name: String, val message: String) : DownloadUi
}

class DeskViewModel(app: Application) : AndroidViewModel(app) {
    private val store = SecureStore(app)
    private val http = AppServices.http
    private var api: ControllerApi? = restoreApi()

    var screen by mutableStateOf(if (api != null) Screen.Devices else Screen.Login)
        private set
    var busy by mutableStateOf(false)
        private set
    var message by mutableStateOf<String?>(null)

    // ---- login
    /** The last server used, else the build's default server (the desktop clients' default). */
    var serverInput by mutableStateOf(store.serverUrl ?: BuildConfig.DEFAULT_SERVER)
    var accountInput by mutableStateOf(store.lastAccount.orEmpty())
    var passwordInput by mutableStateOf("")
    var smsMode by mutableStateOf(false)
    var smsAvailable by mutableStateOf(false)
        private set
    var smsCodeInput by mutableStateOf("")
    var totpNeeded by mutableStateOf(false)
        private set
    var totpInput by mutableStateOf("")
    var organizations by mutableStateOf<List<OrganizationChoice>>(emptyList())
        private set
    var organization by mutableStateOf<String?>(null)

    // ---- devices / mesh / code
    var devices by mutableStateOf<List<Device>>(emptyList())
        private set

    /** The embedded mesh node ([MeshManager]); the only user step is Android's VPN consent ([MeshUi.NeedsConsent]). */
    var mesh by mutableStateOf<MeshUi>(MeshUi.Unknown)
        private set
    var codeInput by mutableStateOf("")
    var codePasswordInput by mutableStateOf("")

    // ---- session
    var session by mutableStateOf<SessionState?>(null)
        private set
    var controls by mutableStateOf(Controls())
        private set
    var pinInput by mutableStateOf("")
    var pinSubmitted by mutableStateOf(false)
        private set
    var pairingDone by mutableStateOf(false)
        private set
    var upload by mutableStateOf<UploadUi?>(null)
        private set
    var download by mutableStateOf<DownloadUi?>(null)
        private set
    var path by mutableStateOf<StreamPath?>(null)
        private set
    var latencyMs by mutableStateOf<Double?>(null)
        private set
    var linkQuality by mutableStateOf<LinkQuality?>(null)
        private set
    var recommended by mutableStateOf<StreamProfile?>(null)
        private set
    var profileChanged by mutableStateOf(false)
        private set

    // ---- companion app (re-checked on every resume, so the buttons never say "install" for an installed app)
    var moonlightInstalled by mutableStateOf(false)
        private set

    /** Consent wait, renewal and path probing of the current session; cancelling it stops all three. */
    private var sessionJob: Job? = null
    private var uploadJob: Job? = null
    private var serverCheckJob: Job? = null
    private var meshJob: Job? = null

    /** What to resume after the user granted the VPN consent (the connect that needed it). */
    private var afterConsent: (() -> Unit)? = null

    init {
        refreshInstalledApps()
        viewModelScope.launch { MeshManager.state.collect { mesh = it } }
        if (api != null) {
            refreshDevices()
            prepareMesh()
        }
    }

    fun refreshInstalledApps() {
        val app = getApplication<Application>()
        val wasInstalled = moonlightInstalled
        moonlightInstalled = ExternalApps.isInstalled(app, ExternalApps.MOONLIGHT)
        // The VPN admits Moonlight only if it was installed when the VPN interface was built: rebuild it now.
        if (moonlightInstalled && !wasInstalled && mesh is MeshUi.Running) {
            viewModelScope.launch(Dispatchers.IO) { MeshManager.reconfigure() }
        }
    }

    /** MainActivity.onResume: re-check Moonlight and bring the mesh back if the app had stopped it. */
    fun onResume() {
        refreshInstalledApps()
        if (api != null && mesh !is MeshUi.Running) prepareMesh()
    }

    /**
     * MainActivity.onStop. With a session: hold its lease (Moonlight is in front now) and keep the mesh, Moonlight
     * streams over it. Without one: stop the mesh, so no VPN stays up while the app is not used.
     */
    fun onBackground() {
        holdSessionInBackground()
        if (session == null) {
            meshJob?.cancel()
            AppServices.scope.launch { MeshManager.stop(getApplication()) }
        }
    }

    private fun restoreApi(): ControllerApi? {
        val key = store.controllerKey ?: return null
        val url = (store.serverUrl?.let(ServerUrl::parse) as? ServerUrl.Result.Ok)?.url ?: return null
        return ControllerApi(url, key, http)
    }

    // ================================================================ helpers

    private fun str(@StringRes id: Int, vararg args: Any): String = getApplication<Application>().getString(id, *args)

    private fun launchBusy(block: suspend () -> Unit) {
        if (busy) return
        busy = true
        message = null
        viewModelScope.launch {
            try {
                block()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Never let an unexpected exception escape: an uncaught one in viewModelScope kills the app.
                report(e)
            } finally {
                busy = false
            }
        }
    }

    private fun report(e: Throwable) {
        message = when (e) {
            is DeskApiException -> {
                handleApiError(e)
                return
            }
            is IOException -> str(R.string.error_network)
            is SerializationException -> str(R.string.error_unexpected)
            is IllegalArgumentException -> e.message ?: str(R.string.error_unexpected)
            else -> str(R.string.error_unexpected)
        }
    }

    private fun handleApiError(e: DeskApiException) {
        when (e.code) {
            // Key rotated on another phone, or controller disabled: sign in again.
            DeskApiException.CONTROLLER_UNAUTHORIZED -> forceSignOut(e.message)
            DeskApiException.NETWORK_NOT_READY -> {
                screen = Screen.Mesh
                message = str(R.string.mesh_not_ready)
                prepareMesh()
            }
            else -> message = e.message
        }
    }

    private fun forceSignOut(reason: String?) {
        clearSession()
        store.signOut()
        api = null
        devices = emptyList()
        stopMesh()
        screen = Screen.Login
        message = reason
    }

    /** Runs blocking client code on the IO pool; cancelling the coroutine interrupts the thread. */
    private suspend fun <T> io(block: () -> T): T = runInterruptible(Dispatchers.IO) { block() }

    private fun requireApi(): ControllerApi = api ?: throw IllegalStateException("not signed in")

    fun navigate(to: Screen) {
        message = null
        if (to == Screen.Mesh && mesh !is MeshUi.Running) prepareMesh()
        screen = to
    }

    // ================================================================ login

    /** Debounced: asks the typed server whether SMS sign-in is available. */
    fun checkServer() {
        serverCheckJob?.cancel()
        val input = serverInput
        val url = (ServerUrl.parse(input) as? ServerUrl.Result.Ok)?.url
        if (url == null) {
            smsAvailable = false
            smsMode = false
            return
        }
        serverCheckJob = viewModelScope.launch {
            delay(SERVER_CHECK_DEBOUNCE_MS)
            val enabled = try {
                io { AccountClient(url, http).options() }.smsEnabled
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                false
            }
            if (serverInput == input) {
                smsAvailable = enabled
                if (!enabled) smsMode = false
            }
        }
    }

    private var account: Pair<HttpUrl, AccountClient>? = null

    /** One account client (and cookie jar) per server URL, kept across the SMS-send and login calls. */
    private fun accountClient(): Pair<HttpUrl, AccountClient> {
        val url = when (val parsed = ServerUrl.parse(serverInput)) {
            is ServerUrl.Result.Ok -> parsed.url
            is ServerUrl.Result.Invalid -> throw IllegalArgumentException(parsed.reason)
        }
        account?.let { if (it.first == url) return it }
        return (url to AccountClient(url, http)).also { account = it }
    }

    fun sendSms() = launchBusy {
        val (_, client) = accountClient()
        io { client.sendLoginSms(accountInput.trim()) }
        message = str(R.string.login_sms_sent)
    }

    fun login() = launchBusy {
        val (url, client) = accountClient()
        val accountName = accountInput.trim()
        val request = DirectLoginRequest(
            account = accountName,
            password = passwordInput.takeIf { !smsMode && it.isNotEmpty() },
            smsCode = smsCodeInput.trim().takeIf { smsMode && it.isNotEmpty() },
            totp = totpInput.trim().takeIf { totpNeeded && it.isNotEmpty() },
            organization = organization,
        )
        try {
            val result = io { client.login(request) }
            val controller = try {
                if (result.restricted) {
                    message = str(R.string.login_totp_enroll_required)
                    return@launchBusy
                }
                // One controller per installation: other phones and the web stay signed in.
                io { client.provisionMobileController(store.installationId, Build.MODEL) }
            } finally {
                // The controller key is all the app keeps: always end the cookie session, also when provisioning
                // failed (e.g. 403 CONTROLLER_DISABLED), so no signed-in browser session lingers on the server.
                withContext(NonCancellable) { runCatching { io { client.logout() } } }
            }
            store.serverUrl = url.toString()
            store.controllerKey = controller.key
            store.lastAccount = accountName
            api = ControllerApi(url, controller.key, http)
            passwordInput = ""
            smsCodeInput = ""
            totpInput = ""
            totpNeeded = false
            organizations = emptyList()
            organization = null
            screen = Screen.Devices
            prepareMesh()
            refreshDevicesNow()
        } catch (e: DeskApiException) {
            when (e.code) {
                DeskApiException.TOTP_REQUIRED -> {
                    totpNeeded = true
                    message = e.message
                }
                DeskApiException.MULTIPLE_ORGANIZATIONS -> {
                    organizations = e.organizations
                    organization = organizations.firstOrNull()?.slug
                    message = e.message
                }
                DeskApiException.TOTP_ENROLLMENT_REQUIRED -> message = str(R.string.login_totp_enroll_required)
                else -> handleApiError(e)
            }
        }
    }

    fun signOut() {
        endSessionQuietly()
        store.signOut()
        api = null
        devices = emptyList()
        stopMesh()
        screen = Screen.Login
    }

    // ================================================================ devices and mesh

    fun refreshDevices() = launchBusy { refreshDevicesNow() }

    private suspend fun refreshDevicesNow() {
        val api = requireApi()
        devices = io { api.devices() }
    }

    /** Starts (or re-checks) the embedded mesh node in the background; the mesh card follows [MeshManager.state]. */
    fun prepareMesh() {
        val api = api ?: return
        if (meshJob?.isActive == true) return
        meshJob = viewModelScope.launch {
            try {
                MeshManager.ensure(getApplication(), api)
            } catch (e: CancellationException) {
                throw e
            } catch (e: DeskApiException) {
                if (e.code == DeskApiException.CONTROLLER_UNAUTHORIZED) forceSignOut(e.message)
            } catch (e: Exception) {
                // Offline or server unreachable: the card stays as it is and the next connect tries again.
            }
        }
    }

    /** "开启安全连接": the result of Android's VPN consent dialog. */
    fun onVpnConsent(granted: Boolean) {
        val retry = afterConsent
        afterConsent = null
        if (!granted) {
            message = str(R.string.mesh_consent_denied)
            return
        }
        if (retry != null) retry() else prepareMesh()
    }

    private fun stopMesh() {
        meshJob?.cancel()
        afterConsent = null
        AppServices.scope.launch { MeshManager.stop(getApplication()) }
    }

    /**
     * Waits for the mesh before a session starts (the server refuses one with `NETWORK_NOT_READY` while this
     * controller's node is offline). Returns false, with the reason on screen, when the session cannot start yet;
     * [retry] runs again once a missing VPN consent was granted.
     */
    private suspend fun meshReady(api: ControllerApi, retry: () -> Unit): Boolean {
        meshJob?.cancel()
        return when (val result = MeshManager.ensure(getApplication(), api)) {
            MeshUi.NeedsConsent -> {
                afterConsent = retry
                message = str(R.string.mesh_consent_needed)
                false
            }
            MeshUi.NodeExists -> {
                screen = Screen.Mesh
                false
            }
            is MeshUi.Failed -> {
                message = str(R.string.mesh_failed, result.message)
                false
            }
            // Running, NotManaged (no mesh needed), Unavailable (built without the node: the server decides).
            else -> true
        }
    }

    /**
     * Creates a session right after the mesh came up. The server reads node presence from Headscale through a
     * cache of a few seconds, so a node that has only just come online can still read as `NETWORK_NOT_READY`: retry
     * that once.
     */
    private suspend fun startAfterMesh(create: () -> SessionState): SessionState = try {
        io(create)
    } catch (e: DeskApiException) {
        if (e.code != DeskApiException.NETWORK_NOT_READY || MeshManager.state.value !is MeshUi.Running) throw e
        delay(NODE_CACHE_GRACE_MS)
        io(create)
    }

    // ================================================================ sessions

    fun connect(device: Device) {
        launchBusy {
            val api = requireApi()
            if (!meshReady(api) { connect(device) }) return@launchBusy
            begin(api, startAfterMesh { api.startSession(device.id) })
        }
    }

    fun connectByCode() {
        val code = codeInput.trim()
        val password = codePasswordInput
        if (!ControllerApi.DEVICE_CODE.matches(code) || !ControllerApi.isValidConnectionPassword(password)) {
            message = str(R.string.code_invalid)
            return
        }
        launchBusy {
            val api = requireApi()
            if (!meshReady(api) { connectByCode() }) return@launchBusy
            val state = startAfterMesh { api.directSession(code, password) }
            codePasswordInput = ""
            begin(api, state)
        }
    }

    /**
     * Shows the new session at once and runs its lifecycle in [sessionJob]: consent wait (cancellable from the
     * waiting screen), then renewal and path probing until the session ends or the user ends it.
     */
    private fun begin(api: ControllerApi, initial: SessionState) {
        clearSession()
        val lease = initial.lease
        session = initial
        controls = initial.controls ?: Controls()
        pinInput = ""
        pinSubmitted = false
        pairingDone = false
        upload = null
        download = null
        profileChanged = false
        path = null
        latencyMs = null
        linkQuality = null
        recommended = null
        screen = if (initial.isPending) Screen.Waiting else Screen.Session
        // Started now, while the app is in the foreground: Android 12+ refuses to start it later from the background.
        SessionService.start(getApplication())
        sessionJob = viewModelScope.launch {
            try {
                runSession(api, initial)
            } catch (e: CancellationException) {
                throw e
            } catch (e: SessionEndedException) {
                sessionEnded(lease, e.end)
            } catch (e: Exception) {
                sessionEnded(lease, SessionEnd.Failed(e))
            }
        }
    }

    private suspend fun runSession(api: ControllerApi, initial: SessionState) {
        val lease = initial.lease
        val lifecycle = SessionLifecycle(ControllerSessionBackend(api))
        val active = if (initial.isPending) {
            lifecycle.awaitConsent(lease) { if (session?.lease == lease) session = it }
        } else initial
        // The create response carries no controls; read the full state once.
        val full = try {
            io { api.session(lease) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            active
        }
        if (session?.lease != lease) return
        session = full
        controls = full.controls ?: controls
        path = StreamPath.fromWire(full.streamPath)
        recommended = full.stream?.let { StreamProfiles.select(it, maxHeight = screenLongSide()) }
        screen = Screen.Session
        val end = coroutineScope {
            val probe = full.address?.let { address -> launch { probePath(api, lease, address) } }
            val files = if (full.capabilities.fileTransfer) launch { receiveFiles(api, lease) } else null
            lifecycle.keepAlive(lease).also {
                probe?.cancel()
                files?.cancel()
            }
        }
        sessionEnded(lease, end)
    }

    private fun screenLongSide(): Int {
        val metrics = getApplication<Application>().resources.displayMetrics
        return maxOf(metrics.widthPixels, metrics.heightPixels).let { long -> maxOf(1080, minOf(long, 2160)) }
    }

    /**
     * Every 15 s: a disco ping to the host through the embedded mesh node (the desktop clients' `tailscale ping`).
     * - A direct pong reports `direct` (or `local` for a LAN endpoint) once per value.
     * - A relayed pong is refused: reported as `relay`, which makes the server end the session (409
     *   `DIRECT_REQUIRED`). The direct-only node never opens DERP, so this is a safety net.
     * - No pong reports nothing: the renewals decide whether the session is still alive.
     * - Latency only adjusts the recommended Moonlight profile (one rung lower while it stays high).
     * A build without the node falls back to the TCP connect time to Sunshine's port, which proves reachability only.
     */
    private suspend fun probePath(api: ControllerApi, lease: String, address: String) {
        val advisor = StreamAdvisor(initialPath = path)
        var firstQuality = true
        while (true) {
            val sample: Pair<StreamPath, Double?>? = if (MeshManager.available) {
                when (val verdict = MeshPath.verdict(MeshManager.ping(address))) {
                    is PathVerdict.Direct -> verdict.path to verdict.latencyMs
                    is PathVerdict.Relayed -> refuseRelay(api, lease)
                    is PathVerdict.Unknown -> null
                }
            } else {
                io { connectLatency(address, SUNSHINE_PORT) }?.let { StreamPath.DIRECT to it }
            }
            val reachedPath = sample?.first
            val measured = sample?.second
            if (measured != null) {
                latencyMs = measured
                advisor.onLatency(measured)?.let { quality ->
                    linkQuality = quality
                    session?.takeIf { it.lease == lease }?.stream?.let { stream ->
                        val next = StreamProfiles.select(stream, quality, maxHeight = screenLongSide())
                        if (advisor.needsRestart(recommended, next)) {
                            profileChanged = !firstQuality && recommended != null
                            recommended = next
                        }
                    }
                    firstQuality = false
                }
            }
            if (reachedPath != null) {
                advisor.onReachable(reachedPath)?.let { reached ->
                    path = reached
                    try {
                        io { api.reportStream(lease, StreamReport(reached.wire, recommended?.tier, measured?.coerceAtMost(60_000.0))) }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: DeskApiException) {
                        // The server ended the session: show its reason and guidance instead of a later renewal error.
                        if (e.code == DeskApiException.DIRECT_REQUIRED) throw SessionEndedException(SessionEnd.Failed(e))
                    } catch (e: Exception) {
                        // Bookkeeping only: the session goes on.
                    }
                }
            }
            delay(PROBE_INTERVAL_MS)
        }
    }

    /**
     * A relayed path: Desk Remote is direct-only. Report it (the server revokes the lease and answers 409
     * `DIRECT_REQUIRED` with its guidance) and end the session with that answer.
     */
    private suspend fun refuseRelay(api: ControllerApi, lease: String): Nothing {
        val error = try {
            io { api.reportStream(lease, StreamReport("relay")) }
            null
        } catch (e: CancellationException) {
            throw e
        } catch (e: DeskApiException) {
            e
        } catch (e: Exception) {
            null
        }
        throw SessionEndedException(
            SessionEnd.Failed(error ?: DeskApiException(409, DeskApiException.DIRECT_REQUIRED, str(R.string.mesh_relay_refused))),
        )
    }

    private fun connectLatency(host: String, port: Int): Double? = try {
        Socket().use { socket ->
            val started = System.nanoTime()
            socket.connect(InetSocketAddress(host, port), 3_000)
            (System.nanoTime() - started) / 1_000_000.0
        }
    } catch (_: IOException) {
        null
    }

    /** The server ended session [lease] (or it could no longer be renewed). Ignored for a session already left. */
    private fun sessionEnded(lease: String, end: SessionEnd) {
        if (session?.lease != lease) return
        val apiError = (end as? SessionEnd.Failed)?.error as? DeskApiException
        if (apiError?.code == DeskApiException.CONTROLLER_UNAUTHORIZED) {
            forceSignOut(apiError.message)
            return
        }
        clearSession()
        screen = Screen.Devices
        message = when (end) {
            is SessionEnd.Expired -> end.error?.message ?: str(R.string.session_ended)
            is SessionEnd.Failed -> when (val error = end.error) {
                is DeskApiException -> error.message
                is IOException -> str(R.string.error_network)
                else -> str(R.string.error_unexpected)
            }
            else -> SessionEndedException(end).message
        }
        refreshDevices()
    }

    /** Stops everything tied to the current session locally (does not tell the server). */
    private fun clearSession() {
        sessionJob?.cancel()
        sessionJob = null
        uploadJob?.cancel()
        uploadJob = null
        session = null
        upload = null
        download = null
        SessionService.stop(getApplication())
    }

    fun endSession() {
        val lease = session?.lease ?: return
        val api = api
        clearSession()
        screen = Screen.Devices
        val release = AppServices.scope.launch { runCatching { api?.endSession(lease) } }
        viewModelScope.launch {
            release.join()
            if (api != null && this@DeskViewModel.api === api) {
                try {
                    devices = io { api.devices() }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // the list refreshes on the next attempt
                }
            }
        }
    }

    /** Releases the session on the server without touching the screen (sign-out, ViewModel cleared). */
    private fun endSessionQuietly() {
        val lease = session?.lease ?: return
        val api = api
        clearSession()
        AppServices.scope.launch { runCatching { api?.endSession(lease) } }
    }

    fun cancelWaiting() = endSession()

    /**
     * Holds the lease for 10 minutes *before* switching to Moonlight (waiting at most 3 s), so the hold is in
     * place even if Android stops the app before [holdSessionInBackground] runs; then calls [launch].
     */
    fun holdThenLaunch(launch: () -> Unit) {
        val lease = session?.lease
        val client = api
        if (lease == null || client == null) {
            launch()
            return
        }
        // The hold runs in the app scope: if it takes longer than 3 s it still completes after Moonlight opens.
        val hold = AppServices.scope.async { runCatching { client.renew(lease, holdSeconds = HOLD_SECONDS) } }
        viewModelScope.launch {
            withTimeoutOrNull(3_000) { hold.await() }
            launch()
        }
    }

    /**
     * Opens Moonlight for the session after confirming a direct path to the host with the embedded node (up to five
     * pings, like the desktop's `tailscale ping --c 5`). A relayed path ends the session; an unconfirmed one keeps the
     * user here with advice. Builds without the node, and opening the store when Moonlight is missing, skip the check.
     */
    fun launchMoonlight(launch: () -> Unit) {
        val current = session
        val address = current?.address
        val client = api
        if (!MeshManager.available || address == null || client == null || !moonlightInstalled) {
            holdThenLaunch(launch)
            return
        }
        launchBusy {
            when (val verdict = MeshPath.awaitDirect { MeshManager.ping(address, 2_500) }) {
                is PathVerdict.Direct -> {
                    verdict.latencyMs?.let { latencyMs = it }
                    holdThenLaunch(launch)
                }
                is PathVerdict.Relayed -> {
                    runCatching { io { client.reportStream(current.lease, StreamReport("relay")) } }
                    if (session?.lease == current.lease) {
                        endSession()
                        message = str(R.string.mesh_relay_refused)
                    }
                }
                is PathVerdict.Unknown -> message = str(R.string.mesh_direct_unconfirmed)
            }
        }
    }

    /** Called when the app goes to the background (usually behind Moonlight): hold the lease for 10 minutes. */
    private fun holdSessionInBackground() {
        val lease = session?.lease ?: return
        if (session?.isActive != true) return
        val client = api ?: return
        AppServices.scope.launch { runCatching { client.renew(lease, holdSeconds = HOLD_SECONDS) } }
    }

    // ---- controls

    fun setControl(update: ControlsUpdate) {
        val lease = session?.lease ?: return
        launchBusy {
            val api = requireApi()
            val updated = io { api.setControls(lease, update) }
            if (session?.lease == lease) controls = updated
        }
    }

    fun lockNow() {
        val lease = session?.lease ?: return
        launchBusy {
            val api = requireApi()
            io { api.lockNow(lease) }
        }
    }

    // ---- pairing

    fun submitPin() {
        val lease = session?.lease ?: return
        val pin = pinInput.trim()
        if (!Regex("^\\d{4}$").matches(pin)) {
            message = str(R.string.session_pin_body)
            return
        }
        launchBusy {
            val api = requireApi()
            io { api.submitPairingPin(lease, pin) }
            pinSubmitted = true
            message = str(R.string.session_pin_sent)
        }
    }

    fun confirmPaired() {
        val lease = session?.lease ?: return
        launchBusy {
            val api = requireApi()
            io { api.pairingComplete(lease) }
            pairingDone = true
        }
    }

    // ---- files

    /** Sends a picked file to the host peer-to-peer. There is no server relay: without a direct path it fails clearly. */
    fun sendFile(uri: Uri) {
        val capabilities = session?.capabilities ?: return
        val lease = session?.lease ?: return
        val api = api ?: return
        if (uploadJob?.isActive == true) return
        val app = getApplication<Application>()
        uploadJob = viewModelScope.launch {
            var name = ""
            try {
                val source = io { ContentUploadSource(app.contentResolver, uri) }
                name = source.name
                if (source.size > capabilities.maxFileTransferMb * 1024 * 1024) {
                    upload = UploadUi.Failed(name, app.getString(R.string.files_too_large, capabilities.maxFileTransferMb.toInt()))
                    return@launch
                }
                val job = coroutineContext[Job]!!
                val result = io {
                    FileTransfers(api, http).send(
                        session?.takeIf { it.lease == lease }?.p2p, source,
                        onProgress = { p ->
                            upload = when (p) {
                                is UploadProgress.Hashing -> UploadUi.Hashing(name, p.bytes.toFloat() / p.total)
                                is UploadProgress.Sending -> UploadUi.Sending(name, p.offset.toFloat() / p.total, p.offset, p.total)
                                is UploadProgress.Retrying -> UploadUi.Retrying(name, p.attempt)
                            }
                        },
                        cancelled = { !job.isActive },
                    )
                }
                // One notice per file: the host's later `file-delivered` update is not shown again.
                upload = UploadUi.Done(result.name)
            } catch (e: CancellationException) {
                upload = null
                throw e
            } catch (e: CancelledException) {
                upload = null
            } catch (e: Exception) {
                upload = UploadUi.Failed(name, failureText(e))
            }
        }
    }

    // ---- incoming files

    /**
     * Follows the controller event stream while the session lasts and fetches the files the host offers
     * (`file-offered`), one at a time, peer-to-peer. Updates are de-duplicated by file id; the host's `file-delivered`
     * for our own sends is skipped (the send already said "sent").
     */
    private suspend fun receiveFiles(api: ControllerApi, lease: String) = coroutineScope {
        val updates = Channel<SessionUpdate>(Channel.UNLIMITED)
        launch { followEvents(api, lease, updates) }
        val seen = HashSet<String>()
        for (update in updates) {
            if (!update.isFromHost || update.type != SessionUpdate.FILE_OFFERED) continue
            val file = update.file ?: continue
            if (seen.add(file.fileId)) receiveOffered(api, lease, file)
        }
    }

    /** Reconnects with backoff (2 s … 30 s) until cancelled. The read is unblocked by cancelling its call. */
    private suspend fun followEvents(api: ControllerApi, lease: String, updates: Channel<SessionUpdate>) {
        var failures = 0
        while (true) {
            val events = ControllerEvents(api)
            val ok = coroutineScope {
                val reader = async(Dispatchers.IO) {
                    runCatching { events.listen(lease, onUpdate = { updates.trySend(it) }) }.isSuccess
                }
                try {
                    reader.await()
                } finally {
                    events.cancel()
                }
            }
            failures = if (ok) 0 else failures + 1
            delay(minOf(30_000L, 2_000L shl minOf(failures, 4)))
        }
    }

    private suspend fun receiveOffered(api: ControllerApi, lease: String, file: OfferedFile) {
        val target = receiveTarget(file.name)
        val job = currentCoroutineContext()[Job]!!
        download = DownloadUi.Receiving(file.name, null, 0)
        try {
            val received = io {
                FileTransfers(api, http).receive(
                    lease, session?.takeIf { it.lease == lease }?.p2p, file, target,
                    onProgress = { p -> downloadProgress(file, p) },
                    cancelled = { !job.isActive },
                )
            }
            download = DownloadUi.Done(file.name, received.file.path)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            download = DownloadUi.Failed(file.name, failureText(e))
        }
    }

    private fun downloadProgress(file: OfferedFile, p: DownloadProgress) {
        if (p is DownloadProgress.Receiving) {
            val total = p.total ?: file.size.takeIf { it > 0 }
            download = DownloadUi.Receiving(file.name, total?.let { p.bytes.toFloat() / it }, p.bytes)
        }
    }

    /** Plain text for a failed transfer; a missing direct path explains what to try (never a raw error code). */
    private fun failureText(e: Exception): String = when (e) {
        is DirectTransferException -> e.message ?: str(R.string.files_direct_failed)
        is DeskApiException -> e.message ?: str(R.string.error_unexpected)
        is IOException -> str(R.string.error_network)
        else -> str(R.string.error_unexpected)
    }

    /** App-specific Downloads folder (no storage permission needed); never overwrites an existing file. */
    private fun receiveTarget(name: String): File {
        val app = getApplication<Application>()
        val dir = app.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: File(app.filesDir, "received")
        dir.mkdirs()
        val safe = name.replace('\\', '/').substringAfterLast('/')
            .replace(Regex("[\\u0000-\\u001f\\u007f:*?\"<>|]"), "_").trim().trimStart('.').ifBlank { "file" }
        val base = safe.substringBeforeLast('.', safe)
        val ext = safe.substring(base.length)
        var candidate = File(dir, safe)
        var n = 1
        while (candidate.exists() || PartFiles.partFile(candidate).exists()) {
            candidate = File(dir, "$base ($n)$ext")
            n += 1
        }
        return candidate
    }

    fun cancelUpload() {
        uploadJob?.cancel()
        upload = null
    }

    override fun onCleared() {
        serverCheckJob?.cancel()
        endSessionQuietly()
        super.onCleared()
    }

    private companion object {
        const val SUNSHINE_PORT = 47989
        const val PROBE_INTERVAL_MS = 15_000L
        const val SERVER_CHECK_DEBOUNCE_MS = 600L
        const val HOLD_SECONDS = 600
        const val NODE_CACHE_GRACE_MS = 2_500L
    }
}
