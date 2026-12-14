package com.deskremote.core

import okhttp3.OkHttpClient
import okhttp3.internal.tls.OkHostnameVerifier
import java.net.Socket
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLSession
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509ExtendedTrustManager
import javax.net.ssl.X509TrustManager

/**
 * The default (bootstrap) Desk Remote server uses a self-signed certificate that the desktop clients pin
 * (`DeskAPI.pinnedBootstrapCertSHA256` / `pinnedBootstrapHosts` in Sources/DeskCore/DeskAPI.swift; keep these values
 * in sync). Only for those hosts, and only when the server presents exactly that certificate (SHA-256 of its DER
 * encoding), the connection is accepted; every other host and certificate goes through normal system validation.
 */
object BootstrapPin {
    const val CERT_SHA256 = "f66d8380de5c03468c3ccc7ac32f9398d64cb7ca4031b731c194e07719c50ef8"
    val HOSTS: Set<String> = setOf(
        "183.195.251.174",
        "remote.aifansuper.com",
        "mesh.remote.aifansuper.com",
        "derp.remote.aifansuper.com",
    )

    /** Lower-case hex SHA-256 of the certificate's DER encoding. */
    fun fingerprint(cert: X509Certificate): String =
        MessageDigest.getInstance("SHA-256").digest(cert.encoded).joinToString("") { "%02x".format(it) }

    /** Adds the pin to [builder]; system trust is unchanged for everything else. */
    fun apply(
        builder: OkHttpClient.Builder,
        hosts: Set<String> = HOSTS,
        certSha256: String = CERT_SHA256,
        platform: X509TrustManager = systemTrustManager(),
    ): OkHttpClient.Builder {
        val trust = PinnedTrustManager(platform, hosts, certSha256)
        val context = SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), null) }
        return builder
            .sslSocketFactory(context.socketFactory, trust)
            .hostnameVerifier(PinnedHostnameVerifier(hosts, certSha256))
    }

    fun systemTrustManager(): X509TrustManager {
        val factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        factory.init(null as KeyStore?)
        return factory.trustManagers.filterIsInstance<X509TrustManager>().first()
    }
}

/**
 * Accepts the pinned leaf certificate for the pinned hosts; delegates everything else to the platform trust manager
 * (on Android the one that applies the network security config).
 */
internal class PinnedTrustManager(
    private val platform: X509TrustManager,
    private val hosts: Set<String>,
    private val certSha256: String,
) : X509ExtendedTrustManager() {
    private fun pinned(chain: Array<out X509Certificate>?, host: String?): Boolean =
        host != null && host.lowercase() in hosts && !chain.isNullOrEmpty() && BootstrapPin.fingerprint(chain[0]) == certSha256

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) {
        val host = (socket as? SSLSocket)?.handshakeSession?.peerHost ?: socket?.inetAddress?.hostAddress
        if (pinned(chain, host)) return
        val delegate = platform as? X509ExtendedTrustManager
        if (delegate != null) delegate.checkServerTrusted(chain, authType, socket) else platform.checkServerTrusted(chain, authType)
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) {
        if (pinned(chain, engine?.peerHost)) return
        val delegate = platform as? X509ExtendedTrustManager
        if (delegate != null) delegate.checkServerTrusted(chain, authType, engine) else platform.checkServerTrusted(chain, authType)
    }

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) =
        platform.checkServerTrusted(chain, authType)

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) =
        throw CertificateException("client certificates are not accepted")

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) =
        throw CertificateException("client certificates are not accepted")

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) =
        throw CertificateException("client certificates are not accepted")

    override fun getAcceptedIssuers(): Array<X509Certificate> = platform.acceptedIssuers
}

/** Normal hostname verification, except that a pinned host presenting the pinned certificate is accepted. */
internal class PinnedHostnameVerifier(
    private val hosts: Set<String>,
    private val certSha256: String,
    private val standard: HostnameVerifier = OkHostnameVerifier,
) : HostnameVerifier {
    override fun verify(hostname: String, session: SSLSession): Boolean {
        if (standard.verify(hostname, session)) return true
        if (hostname.lowercase() !in hosts) return false
        val leaf = runCatching { session.peerCertificates.firstOrNull() as? X509Certificate }.getOrNull() ?: return false
        return BootstrapPin.fingerprint(leaf) == certSha256
    }
}
