package com.deskremote.android

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.deskremote.core.MeshInterfaces
import com.deskremote.core.MeshNetworks
import java.net.Inet4Address

/**
 * The VPN interface of the embedded mesh node ([MeshManager]).
 *
 * Route scope: only the mesh ranges (100.64.0.0/10 and fd7a:115c:a1e0::/48, decided in the Go binding), no default
 * route and no DNS, so the rest of the phone's traffic never touches it. The VPN is also limited to two apps with
 * `addAllowedApplication`: this app (peer-to-peer file transfer) and Moonlight (`com.limelight`, the stream). Without
 * that, every app on the phone could reach the hosts' Sunshine and file ports through this controller's mesh grant.
 * Moonlight installed after the VPN came up is added by [MeshManager.reconfigure] on the next resume.
 *
 * Runs as a foreground service of type `systemExempted`, which Android 14+ allows for an app holding VPN consent
 * (the type the Tailscale app uses for its VpnService); it is only started after [VpnService.prepare] returned null.
 */
class MeshVpnService : VpnService() {
    private val networks = LinkedHashMap<Network, Pair<NetworkCapabilities?, LinkProperties?>>()
    private var underlying: Network? = null
    private var callback: ConnectivityManager.NetworkCallback? = null

    val platform: MeshPlatform = object : MeshPlatform {
        override fun protect(fd: Int): Boolean = this@MeshVpnService.protect(fd)

        override fun establish(addresses: List<String>, routes: List<String>, mtu: Int): Int {
            val builder = Builder()
                .setSession(getString(R.string.mesh_vpn_session))
                .setMtu(mtu)
                .setConfigureIntent(openApp())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setMetered(false) // inherit from the network
            for (address in addresses) {
                val (ip, bits) = cidr(address)
                builder.addAddress(ip, bits)
            }
            for (route in routes) {
                val (ip, bits) = cidr(route)
                builder.addRoute(ip, bits)
            }
            builder.addAllowedApplication(packageName)
            try {
                builder.addAllowedApplication(ExternalApps.MOONLIGHT)
            } catch (_: PackageManager.NameNotFoundException) {
                // Not installed yet: added when the VPN is rebuilt after installation.
            }
            synchronized(networks) { underlying }?.let { builder.setUnderlyingNetworks(arrayOf(it)) }
            val tun = builder.establish() ?: throw IllegalStateException("VPN permission was revoked")
            return tun.detachFd()
        }

        override fun interfaces(): String = MeshInterfaces.current()

        override fun log(line: String) {
            if (BuildConfig.DEBUG || line.startsWith("deskmesh:")) Log.i(TAG, line)
        }
    }

    override fun onCreate() {
        super.onCreate()
        watchNetworks()
        MeshManager.attach(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        showNotification()
        // Not restarted by Android after a kill: the app starts it again (it needs the server for a new key anyway).
        return START_NOT_STICKY
    }

    override fun onRevoke() {
        // The user turned the VPN off in Settings, or another VPN app took over.
        MeshManager.revoked(this)
        stopSelf()
        super.onRevoke()
    }

    override fun onDestroy() {
        callback?.let { runCatching { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) } }
        callback = null
        MeshManager.detach(this)
        super.onDestroy()
    }

    private fun showNotification() {
        NotificationManagerCompat.from(this).createNotificationChannel(
            NotificationChannelCompat.Builder(CHANNEL_ID, NotificationManagerCompat.IMPORTANCE_LOW)
                .setName(getString(R.string.mesh_notification_channel))
                .build(),
        )
        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_session)
            .setContentTitle(getString(R.string.mesh_notification_title))
            .setContentText(getString(R.string.mesh_notification_body))
            .setContentIntent(openApp())
            .setOngoing(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED
        } else 0
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, type)
        } catch (e: RuntimeException) {
            // As the Tailscale app: an established VPN is bound by the system and keeps running regardless.
            Log.w(TAG, "startForeground failed: $e")
        }
    }

    private fun openApp(): PendingIntent = PendingIntent.getActivity(
        this, 0,
        Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    /**
     * Follows the physical networks (never a VPN) and tells the node when the preferred one changes, so it re-binds
     * and re-discovers endpoints at once instead of after its 10-minute poll.
     */
    private fun watchNetworks() {
        val connectivity = getSystemService(ConnectivityManager::class.java)
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = update { networks[network] = null to null }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) =
                update { networks[network] = caps to networks[network]?.second }
            override fun onLinkPropertiesChanged(network: Network, link: LinkProperties) =
                update { networks[network] = networks[network]?.first to link }
            override fun onLost(network: Network) = update { networks.remove(network) }
        }
        try {
            connectivity.registerNetworkCallback(request, cb)
            callback = cb
        } catch (e: RuntimeException) {
            Log.w(TAG, "network callback unavailable: $e")
        }
    }

    private fun update(change: () -> Unit) {
        val picked: Pair<Network?, LinkProperties?>
        synchronized(networks) {
            change()
            val network = MeshNetworks.pick(networks.map { (network, info) ->
                val caps = info.first
                MeshNetworks.Candidate(
                    value = network,
                    internet = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true,
                    notVpn = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) == true,
                    validated = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true,
                    hasDns = info.second?.dnsServers?.isNotEmpty() == true,
                    notMetered = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == true,
                )
            })
            val link = network?.let { networks[it]?.second }
            val key = network to link?.interfaceName
            if (key == (underlying to lastInterface)) return
            underlying = network
            lastInterface = link?.interfaceName
            picked = network to link
        }
        val (network, link) = picked
        setUnderlyingNetworks(network?.let { arrayOf(it) })
        val gateway = link?.routes?.firstOrNull { it.isDefaultRoute && it.gateway is Inet4Address }?.gateway?.hostAddress
        MeshManager.networkChanged(link?.interfaceName, gateway)
    }

    private var lastInterface: String? = null

    companion object {
        private const val TAG = "DeskMesh"
        private const val CHANNEL_ID = "mesh"
        private const val NOTIFICATION_ID = 2

        /** Splits "100.64.0.5/32" into ("100.64.0.5", 32). */
        internal fun cidr(text: String): Pair<String, Int> {
            val ip = text.substringBefore('/')
            val bits = text.substringAfter('/', "").toIntOrNull() ?: if (':' in ip) 128 else 32
            return ip to bits
        }

        /** From the foreground (a user action or a visible screen): Android 12+ refuses background starts. */
        fun start(context: Context) {
            ContextCompat.startForegroundService(context, Intent(context, MeshVpnService::class.java))
        }

        fun stop(context: Context) {
            // stopService, not an intent action: starting the service just to stop it is refused in the background.
            context.stopService(Intent(context, MeshVpnService::class.java))
        }
    }
}
