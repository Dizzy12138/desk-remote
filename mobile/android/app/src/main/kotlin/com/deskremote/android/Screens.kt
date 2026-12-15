package com.deskremote.android

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.deskremote.core.ControlsUpdate
import com.deskremote.core.Device
import com.deskremote.core.LinkQuality
import com.deskremote.core.StreamProfiles

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DeskApp(model: DeskViewModel) {
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(model.message) {
        model.message?.let {
            snackbar.showSnackbar(it)
            model.message = null
        }
    }
    val context = LocalContext.current
    // Android 13+: the ongoing-session notification of SessionService needs the notification permission. Ask once
    // per launch when a session starts; the session works without it (the notification is just hidden).
    val notificationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { }
    // Android's VPN consent for the embedded mesh ("开启安全连接"). Registered here, always in composition, so the
    // result is delivered even if the card that launched it is gone by then.
    val vpnConsent = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        model.onVpnConsent(result.resultCode == Activity.RESULT_OK)
    }
    val requestVpn: () -> Unit = {
        val intent = VpnService.prepare(context)
        if (intent == null) model.onVpnConsent(true) else vpnConsent.launch(intent)
    }
    var notificationAsked by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(model.screen) {
        val inSession = model.screen == Screen.Waiting || model.screen == Screen.Session
        if (inSession && !notificationAsked && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationAsked = true
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }
    when (model.screen) {
        Screen.Code, Screen.Mesh -> BackHandler { model.navigate(Screen.Devices) }
        // Back on the session screen must not finish the activity (on Android 11 and older that clears the
        // ViewModel and ends the session): send the task to the background instead, like Home.
        Screen.Session -> BackHandler { (context as? Activity)?.moveTaskToBack(true) }
        else -> Unit
    }
    val title = when (model.screen) {
        Screen.Login -> R.string.login_title
        Screen.Devices -> R.string.devices_title
        Screen.Code -> R.string.code_title
        Screen.Mesh -> R.string.devices_mesh
        Screen.Waiting -> R.string.waiting_title
        Screen.Session -> R.string.session_title
    }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(title)) },
                navigationIcon = {
                    if (model.screen == Screen.Code || model.screen == Screen.Mesh) {
                        TextButton(onClick = { model.navigate(Screen.Devices) }) { Text(stringResource(R.string.action_back)) }
                    }
                },
                actions = {
                    if (model.screen == Screen.Devices) {
                        TextButton(onClick = model::signOut) { Text(stringResource(R.string.action_sign_out)) }
                    }
                },
            )
        },
        snackbarHost = { SnackbarHost(snackbar) },
    ) { padding ->
        Column(Modifier.padding(padding).fillMaxSize().imePadding()) {
            if (model.busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            when (model.screen) {
                Screen.Login -> LoginScreen(model)
                Screen.Devices -> DevicesScreen(model, requestVpn)
                Screen.Code -> CodeScreen(model, requestVpn)
                Screen.Mesh -> MeshScreen(model, requestVpn)
                Screen.Waiting -> WaitingScreen(model)
                Screen.Session -> SessionScreen(model, requestVpn)
            }
        }
    }
}

@Composable
private fun LoginScreen(model: DeskViewModel) {
    Column(
        Modifier.verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        OutlinedTextField(
            value = model.serverInput, onValueChange = { model.serverInput = it },
            label = { Text(stringResource(R.string.login_server)) },
            placeholder = { Text(stringResource(R.string.login_server_hint)) },
            supportingText = { Text(stringResource(R.string.login_https_only)) },
            singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
            modifier = Modifier.fillMaxWidth(),
        )
        LaunchedEffect(model.serverInput) { model.checkServer() }
        OutlinedTextField(
            value = model.accountInput, onValueChange = { model.accountInput = it },
            label = { Text(stringResource(R.string.login_account)) }, singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email), modifier = Modifier.fillMaxWidth(),
        )
        if (model.smsMode) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(
                    value = model.smsCodeInput, onValueChange = { model.smsCodeInput = it.filter(Char::isDigit).take(6) },
                    label = { Text(stringResource(R.string.login_sms_code)) }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword), modifier = Modifier.weight(1f),
                )
                Spacer(Modifier.width(8.dp))
                OutlinedButton(onClick = model::sendSms, enabled = !model.busy) { Text(stringResource(R.string.login_send_sms)) }
            }
        } else {
            OutlinedTextField(
                value = model.passwordInput, onValueChange = { model.passwordInput = it },
                label = { Text(stringResource(R.string.login_password)) }, singleLine = true,
                visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth(),
            )
        }
        if (model.smsAvailable) {
            TextButton(onClick = { model.smsMode = !model.smsMode }) {
                Text(stringResource(if (model.smsMode) R.string.login_use_password else R.string.login_use_sms))
            }
        }
        if (model.totpNeeded) {
            OutlinedTextField(
                value = model.totpInput, onValueChange = { model.totpInput = it.filter(Char::isDigit).take(6) },
                label = { Text(stringResource(R.string.login_totp)) },
                supportingText = { Text(stringResource(R.string.login_totp_hint)) }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword), modifier = Modifier.fillMaxWidth(),
            )
        }
        if (model.organizations.isNotEmpty()) {
            Text(stringResource(R.string.login_organization), style = MaterialTheme.typography.titleSmall)
            model.organizations.forEach { org ->
                Row(Modifier.fillMaxWidth().clickable { model.organization = org.slug }, verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(selected = model.organization == org.slug, onClick = { model.organization = org.slug })
                    Text("${org.name}（${org.slug}）")
                }
            }
        }
        Button(onClick = model::login, enabled = !model.busy, modifier = Modifier.fillMaxWidth()) {
            Text(stringResource(R.string.login_submit))
        }
    }
}

@Composable
private fun DevicesScreen(model: DeskViewModel, requestVpn: () -> Unit) {
    Column(Modifier.fillMaxSize()) {
        MeshConsentCard(model, requestVpn, Modifier.padding(horizontal = 16.dp))
        Row(Modifier.padding(16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { model.navigate(Screen.Code) }) { Text(stringResource(R.string.devices_connect_code)) }
            OutlinedButton(onClick = { model.navigate(Screen.Mesh) }) { Text(stringResource(R.string.devices_mesh)) }
            OutlinedButton(onClick = model::refreshDevices) { Text(stringResource(R.string.action_refresh)) }
        }
        if (model.devices.isEmpty() && !model.busy) {
            Text(stringResource(R.string.devices_empty), Modifier.padding(16.dp))
        }
        LazyColumn(Modifier.fillMaxSize()) {
            items(model.devices, key = { it.id }) { device -> DeviceRow(device, enabled = !model.busy) { model.connect(device) } }
        }
    }
}

@Composable
private fun DeviceRow(device: Device, enabled: Boolean, onConnect: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(device.name, style = MaterialTheme.typography.titleMedium)
            val status = when {
                device.occupied -> stringResource(R.string.device_occupied)
                device.status == "ready" -> stringResource(R.string.device_ready)
                device.status == "offline" -> stringResource(R.string.device_offline)
                else -> device.statusDetail ?: stringResource(R.string.device_unavailable)
            }
            Text(listOfNotNull(device.code, status).joinToString(" · "), style = MaterialTheme.typography.bodySmall)
        }
        Button(onClick = onConnect, enabled = enabled && device.isReady && !device.occupied) {
            Text(stringResource(R.string.device_connect))
        }
    }
    HorizontalDivider()
}

@Composable
private fun CodeScreen(model: DeskViewModel, requestVpn: () -> Unit) {
    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        MeshConsentCard(model, requestVpn)
        OutlinedTextField(
            value = model.codeInput, onValueChange = { model.codeInput = it.filter(Char::isDigit).take(9) },
            label = { Text(stringResource(R.string.code_device_code)) }, singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            // 6–64 characters, spaces allowed inside: trimmed only when submitted.
            value = model.codePasswordInput, onValueChange = { model.codePasswordInput = it.take(64) },
            label = { Text(stringResource(R.string.code_password)) }, singleLine = true,
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth(),
        )
        Button(onClick = model::connectByCode, enabled = !model.busy, modifier = Modifier.fillMaxWidth()) {
            Text(stringResource(R.string.code_submit))
        }
    }
}

@Composable
private fun WaitingScreen(model: DeskViewModel) {
    BackHandler { model.cancelWaiting() }
    Column(Modifier.fillMaxSize().padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center) {
        CircularProgressIndicator()
        Spacer(Modifier.height(16.dp))
        Text(stringResource(R.string.waiting_body))
        Spacer(Modifier.height(16.dp))
        OutlinedButton(onClick = model::cancelWaiting) { Text(stringResource(R.string.action_cancel)) }
    }
}

@Composable
private fun CopyRow(label: String, value: String, sensitive: Boolean = false) {
    val context = LocalContext.current
    val copied = stringResource(R.string.action_copied)
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.weight(1f)) {
            Text(label, style = MaterialTheme.typography.labelMedium)
            Text(value, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium)
        }
        TextButton(onClick = {
            ExternalApps.copy(context, label, value, sensitive)
            android.widget.Toast.makeText(context, copied, android.widget.Toast.LENGTH_SHORT).show()
        }) { Text(stringResource(R.string.action_copy)) }
    }
}

@Composable
private fun StepCard(title: String, modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Card(modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            content()
        }
    }
}

/**
 * The only mesh step left for the user: Android's one-time VPN consent for the embedded node. Shown only while it is
 * missing; everything else (login server, one-time key, enrollment) happens without the user.
 */
@Composable
private fun MeshConsentCard(model: DeskViewModel, requestVpn: () -> Unit, modifier: Modifier = Modifier) {
    if (model.mesh != MeshUi.NeedsConsent) return
    StepCard(stringResource(R.string.mesh_consent_title), modifier) {
        Text(stringResource(R.string.mesh_consent_body))
        Button(onClick = requestVpn, enabled = !model.busy) { Text(stringResource(R.string.mesh_consent_action)) }
    }
}

/** "安全连接" screen: state of the embedded node, with the consent step or a retry when needed. */
@Composable
private fun MeshScreen(model: DeskViewModel, requestVpn: () -> Unit) {
    Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp)) {
        MeshConsentCard(model, requestVpn)
        StepCard(stringResource(R.string.mesh_title)) {
            Text(stringResource(R.string.mesh_body), style = MaterialTheme.typography.bodySmall)
            when (val mesh = model.mesh) {
                is MeshUi.Running -> {
                    Text(stringResource(R.string.mesh_running))
                    CopyRow(stringResource(R.string.mesh_address), mesh.address)
                }
                MeshUi.Unknown, MeshUi.Starting -> Text(stringResource(R.string.mesh_starting))
                MeshUi.NeedsConsent -> Text(stringResource(R.string.mesh_consent_needed))
                MeshUi.NotManaged -> Text(stringResource(R.string.mesh_not_managed))
                MeshUi.Unavailable -> Text(stringResource(R.string.mesh_unavailable))
                MeshUi.NodeExists -> Text(stringResource(R.string.mesh_node_exists))
                is MeshUi.Failed -> Text(stringResource(R.string.mesh_failed, mesh.message), color = MaterialTheme.colorScheme.error)
            }
            if (model.mesh !is MeshUi.Running && model.mesh != MeshUi.NeedsConsent) {
                OutlinedButton(onClick = model::prepareMesh) { Text(stringResource(R.string.action_retry)) }
            }
        }
    }
}

@Composable
private fun SessionScreen(model: DeskViewModel, requestVpn: () -> Unit) {
    val session = model.session ?: return
    val context = LocalContext.current
    val caps = session.capabilities
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        uri?.let(model::sendFile)
    }
    Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 8.dp)) {
        // Only if the VPN was turned off during the session (Settings, or another VPN app took over).
        MeshConsentCard(model, requestVpn)

        StepCard(stringResource(R.string.session_moonlight_title)) {
            Text(stringResource(R.string.session_moonlight_body))
            session.address?.let { CopyRow(stringResource(R.string.session_host_address), it) }
            val installed = model.moonlightInstalled
            Button(onClick = { model.launchMoonlight { ExternalApps.launchOrInstall(context, ExternalApps.MOONLIGHT) } }, enabled = !model.busy) {
                Text(stringResource(if (installed) R.string.session_open_moonlight else R.string.session_install_moonlight))
            }
        }

        StepCard(stringResource(R.string.session_pin_title)) {
            Text(stringResource(R.string.session_pin_body))
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(
                    value = model.pinInput, onValueChange = { model.pinInput = it.filter(Char::isDigit).take(4) },
                    label = { Text(stringResource(R.string.session_pin)) }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword), modifier = Modifier.weight(1f),
                )
                Spacer(Modifier.width(8.dp))
                Button(onClick = model::submitPin, enabled = !model.busy && model.pinInput.length == 4) {
                    Text(stringResource(R.string.session_pin_submit))
                }
            }
            if (model.pinSubmitted) {
                // The host does not report a finished pairing to the server, so the user confirms it here.
                if (model.pairingDone) {
                    Text(stringResource(R.string.session_pin_done))
                } else {
                    Text(stringResource(R.string.session_pin_confirm_hint), style = MaterialTheme.typography.bodySmall)
                    OutlinedButton(onClick = model::confirmPaired) { Text(stringResource(R.string.session_pin_done)) }
                }
            }
        }

        StepCard(stringResource(R.string.session_launch_title)) {
            Text(stringResource(R.string.session_launch_body))
            model.recommended?.let {
                Text(stringResource(R.string.session_profile), style = MaterialTheme.typography.labelMedium)
                Text(StreamProfiles.describe(it), fontFamily = FontFamily.Monospace)
            }
            model.path?.let { path ->
                val latency = model.latencyMs?.let { " · %.0f ms".format(it) }.orEmpty()
                val quality = model.linkQuality?.takeIf { it == LinkQuality.HIGH_LATENCY }?.let { " · ${it.label}" }.orEmpty()
                Text("${stringResource(R.string.session_path)}：${path.label}$latency$quality", style = MaterialTheme.typography.bodySmall)
            }
            if (model.profileChanged) Text(stringResource(R.string.session_path_changed), color = MaterialTheme.colorScheme.error)
            Button(onClick = { model.launchMoonlight { ExternalApps.launchOrInstall(context, ExternalApps.MOONLIGHT) } }, enabled = !model.busy) {
                Text(stringResource(R.string.session_launch_moonlight))
            }
        }

        // This release advertises no host-side controls; show the card only when the server does.
        if (caps.anyControl) {
            StepCard(stringResource(R.string.controls_title)) {
                ControlSwitch(R.string.control_privacy, R.string.control_privacy_desc, model.controls.privacyScreen, caps.privacyScreen, model.busy) {
                    model.setControl(ControlsUpdate(privacyScreen = it))
                }
                ControlSwitch(R.string.control_block_input, R.string.control_block_input_desc, model.controls.blockInput, caps.blockInput, model.busy) {
                    model.setControl(ControlsUpdate(blockInput = it))
                }
                ControlSwitch(R.string.control_lock_on_end, R.string.control_lock_on_end_desc, model.controls.lockOnEnd, caps.lockOnEnd, model.busy) {
                    model.setControl(ControlsUpdate(lockOnEnd = it))
                }
                OutlinedButton(onClick = model::lockNow, enabled = caps.remoteLock && !model.busy) {
                    Text(stringResource(R.string.control_lock_now))
                }
                if (!caps.remoteLock) Text(stringResource(R.string.control_not_available), style = MaterialTheme.typography.bodySmall)
            }
        }

        StepCard(stringResource(R.string.files_title)) {
            if (!caps.fileTransfer) {
                Text(stringResource(R.string.files_disabled))
            } else {
                UploadProgressView(model)
                val sending = model.upload.let { it is UploadUi.Hashing || it is UploadUi.Sending || it is UploadUi.Retrying }
                if (sending) {
                    OutlinedButton(onClick = model::cancelUpload) { Text(stringResource(R.string.files_cancel)) }
                } else {
                    Button(onClick = { picker.launch(arrayOf("*/*")) }) { Text(stringResource(R.string.files_pick)) }
                }
                DownloadProgressView(model)
            }
        }

        if (!caps.clipboard || !caps.anyControl) {
            Text(
                stringResource(R.string.session_features_unavailable),
                style = MaterialTheme.typography.bodySmall,
                modifier = Modifier.padding(vertical = 6.dp),
            )
        }

        Button(
            onClick = model::endSession,
            modifier = Modifier.fillMaxWidth().padding(vertical = 12.dp),
        ) { Text(stringResource(R.string.session_end)) }
    }
}

@Composable
private fun UploadProgressView(model: DeskViewModel) {
    when (val u = model.upload) {
        null -> Unit
        is UploadUi.Hashing -> {
            Text("${stringResource(R.string.files_hashing)} ${u.name}")
            LinearProgressIndicator(progress = { u.fraction }, modifier = Modifier.fillMaxWidth())
        }
        is UploadUi.Sending -> {
            Text("${stringResource(R.string.files_sending)} ${u.name} · ${u.sent / 1_048_576}/${u.total / 1_048_576} MB · ${stringResource(R.string.files_route_direct)}")
            LinearProgressIndicator(progress = { u.fraction }, modifier = Modifier.fillMaxWidth())
        }
        is UploadUi.Retrying -> Text("${stringResource(R.string.files_retrying)}（${u.attempt}）")
        is UploadUi.Done -> Text("${stringResource(R.string.files_done)}：${u.name}")
        is UploadUi.Failed -> Text("${u.name}：${u.message}", color = MaterialTheme.colorScheme.error)
    }
}

@Composable
private fun DownloadProgressView(model: DeskViewModel) {
    when (val d = model.download) {
        null -> Unit
        is DownloadUi.Receiving -> {
            Text("${stringResource(R.string.files_receiving)} ${d.name} · ${d.received / 1_048_576} MB · ${stringResource(R.string.files_route_direct)}")
            val fraction = d.fraction
            if (fraction != null) {
                LinearProgressIndicator(progress = { fraction }, modifier = Modifier.fillMaxWidth())
            } else {
                LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
            }
        }
        is DownloadUi.Done -> Text(stringResource(R.string.files_received, d.name, d.path))
        is DownloadUi.Failed -> Text("${d.name}：${d.message}", color = MaterialTheme.colorScheme.error)
    }
}

@Composable
private fun ControlSwitch(title: Int, description: Int, checked: Boolean, allowed: Boolean, busy: Boolean, onChange: (Boolean) -> Unit) {
    // Turning a control off is always allowed; turning it on needs the capability.
    val enabled = !busy && (allowed || checked)
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.weight(1f)) {
            Text(stringResource(title))
            Text(
                stringResource(if (allowed) description else R.string.control_not_available),
                style = MaterialTheme.typography.bodySmall,
            )
        }
        Switch(checked = checked, onCheckedChange = onChange, enabled = enabled)
    }
}
