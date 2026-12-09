package com.deskremote.android

import android.app.Application
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.deskremote.core.AccountClient
import com.deskremote.core.ControllerApi
import com.deskremote.core.ControllerSessionBackend
import com.deskremote.core.Controls
import com.deskremote.core.ControlsUpdate
import com.deskremote.core.DeskApiException
import com.deskremote.core.Device
import com.deskremote.core.DirectLoginRequest
import com.deskremote.core.LatencyPathEstimator
import com.deskremote.core.NetworkTicket
import com.deskremote.core.OrganizationChoice
import com.deskremote.core.ResumableUploader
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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket

enum class Screen { Login, Devices, Code, Mesh, Waiting, Session }

sealed interface UploadUi {
    data class Hashing(val name: String, val fraction: Float) : UploadUi
    data class Sending(val name: String, val fraction: Float, val sent: Long, val total: Long) : UploadUi
    data class Retrying(val name: String, val attempt: Int) : UploadUi
    data class Done(val name: String) : UploadUi
    data class Failed(val name: String, val message: String) : UploadUi
}

sealed interface MeshUi {
    data object Unknown : MeshUi
    data object NotManaged : MeshUi
    data object AlreadyEnrolled : MeshUi
    data class Ticket(val ticket: NetworkTicket) : MeshUi
}

class DeskViewModel(app: Application) : AndroidViewModel(app) {
    private val store = SecureStore(app)

    var screen by mutableStateOf(if (store.controllerKey != null && store.serverUrl != null) Screen.Devices else Screen.Login)
        private set
    var busy by mutableStateOf(false)
        private set
    var message by mutableStateOf<String?>(null)

    // ---- login
    var serverInput by mutableStateOf(store.serverUrl.orEmpty())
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
    var clipboardInput by mutableStateOf("")
    var upload by mutableStateOf<UploadUi?>(null)
        private set
    var path by mutableStateOf<StreamPath?>(null)
        private set
    var latencyMs by mutableStateOf<Double?>(null)
        private set
    var recommended by mutableStateOf<StreamProfile?>(null)
        private set
    var profileChanged by mutableStateOf(false)
        private set

    private var api: ControllerApi? = null
    private var sessionJobs = mutableListOf<Job>()
    private var uploadJob: Job? = null

    init {
        if (screen == Screen.Devices) {
            api = ControllerApi(ServerUrl.require(store.serverUrl!!), store.controllerKey!!)
            refreshDevices()
        }
    }

    // ================================================================ helpers

    private fun launchBusy(block: suspend () -> Unit) {
        if (busy) return
        busy = true
        message = null
        viewModelScope.launch {
            try {
                block()
            } catch (e: CancellationException) {
                throw e
            } catch (e: DeskApiException) {
                handleApiError(e)
            } catch (e: IOException) {
                message = getApplication<Application>().getString(R.string.error_network)
            } catch (e: IllegalArgumentException) {
                message = e.message
            } finally {
                busy = false
            }
        }
    }

    private fun handleApiError(e: DeskApiException) {
        when (e.code) {
            DeskApiException.CONTROLLER_UNAUTHORIZED -> {
                // Key rotated on another phone, or controller disabled: sign in again.
                store.signOut()
                api = null
                screen = Screen.Login
                message = e.message
            }
            DeskApiException.NETWORK_NOT_READY -> {
                screen = Screen.Mesh
                message = getApplication<Application>().getString(R.string.mesh_not_ready)
            }
            else -> message = e.message
        }
    }

    private suspend fun <T> io(block: () -> T): T = withContext(Dispatchers.IO) { block() }

    private fun requireApi(): ControllerApi = api ?: throw IllegalStateException("not signed in")

    fun navigate(to: Screen) {
        message = null
        if (to == Screen.Mesh && mesh == MeshUi.Unknown) loadMesh()
        screen = to
    }

    // ================================================================ login

    fun checkServer() {
        val url = (ServerUrl.parse(serverInput) as? ServerUrl.Result.Ok)?.url ?: return
        viewModelScope.launch {
            smsAvailable = runCatching { io { AccountClient(url).options() }.smsEnabled }.getOrDefault(false)
        }
    }

    private var account: Pair<String, AccountClient>? = null

    /** One account client (and cookie jar) per server URL, kept across the SMS-send and login calls. */
    private fun accountClient(): AccountClient {
        val url = when (val parsed = ServerUrl.parse(serverInput)) {
            is ServerUrl.Result.Ok -> parsed.url
            is ServerUrl.Result.Invalid -> throw IllegalArgumentException(parsed.reason)
        }
        account?.let { (saved, client) -> if (saved == url.toString()) return client }
        store.serverUrl = url.toString()
        return AccountClient(url).also { account = url.toString() to it }
    }

    fun sendSms() = launchBusy {
        val client = accountClient()
        io { client.sendLoginSms(accountInput.trim()) }
        message = getApplication<Application>().getString(R.string.login_sms_sent)
    }

    fun login() = launchBusy {
        val client = accountClient()
        val request = DirectLoginRequest(
            account = accountInput.trim(),
            password = passwordInput.takeIf { !smsMode && it.isNotEmpty() },
            smsCode = smsCodeInput.trim().takeIf { smsMode && it.isNotEmpty() },
            totp = totpInput.trim().takeIf { totpNeeded && it.isNotEmpty() },
            organization = organization,
        )
        try {
            val result = io { client.login(request) }
            if (result.restricted) {
                message = getApplication<Application>().getString(R.string.login_totp_enroll_required)
                io { client.logout() }
                return@launchBusy
            }
            val controller = io { client.provisionMobileController() }
            io { client.logout() } // the controller key is all the app keeps
            store.controllerKey = controller.key
            store.lastAccount = accountInput.trim()
            api = ControllerApi(ServerUrl.require(store.serverUrl!!), controller.key)
            passwordInput = ""
            smsCodeInput = ""
            totpInput = ""
            totpNeeded = false
            organizations = emptyList()
            organization = null
            mesh = MeshUi.Unknown
            screen = Screen.Devices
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
                DeskApiException.TOTP_ENROLLMENT_REQUIRED ->
                    message = getApplication<Application>().getString(R.string.login_totp_enroll_required)
                else -> message = e.message
            }
        }
    }

    fun signOut() {
        endSessionQuietly()
        store.signOut()
        api = null
        devices = emptyList()
        mesh = MeshUi.Unknown
        screen = Screen.Login
    }

    // ================================================================ devices and mesh

    fun refreshDevices() = launchBusy { refreshDevicesNow() }

    private suspend fun refreshDevicesNow() {
        val api = requireApi()
        devices = io { api.devices() }
    }

    fun loadMesh() = launchBusy {
        val api = requireApi()
        if (!io { api.networkStatus() }.managed) {
            mesh = MeshUi.NotManaged
            return@launchBusy
        }
        mesh = try {
            MeshUi.Ticket(io { api.networkEnroll() })
        } catch (e: DeskApiException) {
            if (e.code == DeskApiException.NETWORK_NODE_EXISTS) MeshUi.AlreadyEnrolled else throw e
        }
    }

    // ================================================================ sessions

    fun connect(device: Device) = launchBusy {
        val api = requireApi()
        begin(io { api.startSession(device.id) })
    }

    fun connectByCode() {
        val code = codeInput.trim()
        val password = codePasswordInput.trim()
        if (!ControllerApi.DEVICE_CODE.matches(code) || !ControllerApi.CONNECTION_PASSWORD.matches(password)) {
            message = getApplication<Application>().getString(R.string.code_invalid)
            return
        }
        launchBusy {
            val api = requireApi()
            begin(io { api.directSession(code, password) })
            codePasswordInput = ""
        }
    }

    private suspend fun begin(initial: SessionState) {
        val api = requireApi()
        session = initial
        pinInput = ""
        pinSubmitted = false
        pairingDone = false
        upload = null
        profileChanged = false
        val lifecycle = SessionLifecycle(ControllerSessionBackend(api))
        val active = if (initial.isPending) {
            screen = Screen.Waiting
            try {
                lifecycle.awaitConsent(initial.lease) { session = it }
            } catch (e: SessionEndedException) {
                session = null
                screen = Screen.Devices
                message = e.message
                return
            }
        } else initial
        // The create response carries no controls; read the full state once.
        val full = runCatching { io { api.session(active.lease) } }.getOrDefault(active)
        session = full
        controls = full.controls ?: Controls()
        path = StreamPath.fromWire(full.streamPath)
        recommended = full.stream?.let { StreamProfiles.select(it, path ?: StreamPath.DIRECT, maxHeight = screenLongSide()) }
        screen = Screen.Session
        startSessionJobs(lifecycle, full)
    }

    private fun screenLongSide(): Int {
        val metrics = getApplication<Application>().resources.displayMetrics
        return maxOf(metrics.widthPixels, metrics.heightPixels).let { long -> maxOf(1080, minOf(long, 2160)) }
    }

    private fun startSessionJobs(lifecycle: SessionLifecycle, state: SessionState) {
        cancelSessionJobs()
        sessionJobs += viewModelScope.launch {
            val end = lifecycle.keepAlive(state.lease)
            onSessionEnded(end)
        }
        val address = state.address ?: return
        sessionJobs += viewModelScope.launch { probePath(state, address) }
    }

    /**
     * Every 15 s: TCP connect latency to the host's Sunshine port over the mesh → estimated path (heuristic,
     * see LatencyPathEstimator) → debounced → reported; the server answers with the recommended profile.
     */
    private suspend fun probePath(state: SessionState, address: String) {
        val api = requireApi()
        val estimator = LatencyPathEstimator()
        val advisor = StreamAdvisor(initialPath = path)
        while (viewModelScope.isActive) {
            val measured = io { connectLatency(address, SUNSHINE_PORT) }
            if (measured != null) {
                latencyMs = measured
                val sample = estimator.estimate(measured, advisor.currentPath)
                val changed = advisor.onProbe(sample)
                if (changed != null) {
                    path = changed
                    runCatching {
                        io { api.reportStream(state.lease, StreamReport(changed.wire, recommended?.tier, measured)) }
                    }.onSuccess { result ->
                        val next = StreamProfiles.select(result.stream, changed, maxHeight = screenLongSide())
                        if (advisor.needsRestart(recommended, next)) {
                            profileChanged = recommended != null
                            recommended = next
                        }
                    }
                }
            }
            delay(PROBE_INTERVAL_MS)
        }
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

    private fun onSessionEnded(end: SessionEnd) {
        cancelSessionJobs()
        uploadJob?.cancel()
        session = null
        screen = Screen.Devices
        message = when (end) {
            is SessionEnd.Expired -> end.error?.message ?: getApplication<Application>().getString(R.string.session_ended)
            else -> SessionEndedException(end).message
        }
        refreshDevices()
    }

    private fun cancelSessionJobs() {
        sessionJobs.forEach { it.cancel() }
        sessionJobs.clear()
    }

    fun endSession() {
        val lease = session?.lease ?: return
        cancelSessionJobs()
        uploadJob?.cancel()
        val api = api
        session = null
        screen = Screen.Devices
        viewModelScope.launch {
            withContext(NonCancellable + Dispatchers.IO) { runCatching { api?.endSession(lease) } }
            runCatching { refreshDevicesNow() }
        }
    }

    private fun endSessionQuietly() {
        val lease = session?.lease ?: return
        val api = api
        cancelSessionJobs()
        session = null
        viewModelScope.launch(NonCancellable + Dispatchers.IO) { runCatching { api?.endSession(lease) } }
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
        viewModelScope.launch {
            withTimeoutOrNull(3_000) { runCatching { io { client.renew(lease, holdSeconds = 600) } } }
            launch()
        }
    }

    /** Called when the app goes to the background (usually behind Moonlight): hold the lease for 10 minutes. */
    fun holdSessionInBackground() {
        val lease = session?.lease ?: return
        val client = api ?: return
        viewModelScope.launch { runCatching { io { client.renew(lease, holdSeconds = 600) } } }
    }

    // ---- controls

    fun setControl(update: ControlsUpdate) {
        val lease = session?.lease ?: return
        launchBusy {
            val api = requireApi()
            controls = io { api.setControls(lease, update) }
        }
    }

    fun lockNow() {
        val lease = session?.lease ?: return
        launchBusy { io { requireApi().lockNow(lease) } }
    }

    // ---- pairing

    fun submitPin() {
        val lease = session?.lease ?: return
        val pin = pinInput.trim()
        if (!Regex("^\\d{4}$").matches(pin)) {
            message = getApplication<Application>().getString(R.string.session_pin_body)
            return
        }
        launchBusy {
            io { requireApi().submitPairingPin(lease, pin) }
            pinSubmitted = true
            message = getApplication<Application>().getString(R.string.session_pin_sent)
        }
    }

    fun confirmPaired() {
        val lease = session?.lease ?: return
        launchBusy {
            io { requireApi().pairingComplete(lease) }
            pairingDone = true
        }
    }

    // ---- clipboard

    fun sendClipboard() {
        val lease = session?.lease ?: return
        val text = clipboardInput
        if (text.isEmpty()) return
        launchBusy {
            io { requireApi().sendClipboard(lease, text) }
            clipboardInput = ""
            message = getApplication<Application>().getString(R.string.clipboard_sent)
        }
    }

    // ---- files

    fun sendFile(uri: Uri) {
        val lease = session?.lease ?: return
        val capabilities = session?.capabilities ?: return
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
                val resume = store.pendingUpload?.takeIf { it.uri == uri.toString() && it.lease == lease }?.checkpoint()
                val job = coroutineContext[Job]!!
                val result = io {
                    ResumableUploader(requireApi()).upload(
                        lease, source, resume,
                        onCheckpoint = { cp ->
                            store.pendingUpload = SecureStore.PendingUpload(uri.toString(), cp.lease, cp.uploadId, cp.name, cp.size, cp.sha256)
                        },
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
                store.pendingUpload = null
                upload = UploadUi.Done(result.name ?: name)
            } catch (e: CancellationException) {
                upload = null
                throw e
            } catch (e: DeskApiException) {
                if (e.code == DeskApiException.UPLOAD_NOT_FOUND) store.pendingUpload = null
                upload = UploadUi.Failed(name, e.message ?: "")
            } catch (e: Exception) {
                upload = if (e is com.deskremote.core.CancelledException) null
                else UploadUi.Failed(name, e.message ?: app.getString(R.string.error_network))
            }
        }
    }

    fun cancelUpload() {
        uploadJob?.cancel()
        upload = null
    }

    override fun onCleared() {
        endSessionQuietly()
        super.onCleared()
    }

    private companion object {
        const val SUNSHINE_PORT = 47989
        const val PROBE_INTERVAL_MS = 15_000L
    }
}
