package com.deskremote.core

import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.io.IOException
import java.security.KeyStore
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/** The desktop clients' certificate pin for the default server, applied to OkHttp. */
class BootstrapTrustTest {
    @TempDir
    lateinit var dir: File

    private class SelfSigned(val context: SSLContext, val fingerprint: String)

    /** A throwaway self-signed certificate made with the JDK's keytool (no extra test dependencies). */
    private fun selfSigned(name: String, san: String?): SelfSigned {
        val store = File(dir, "$name.p12")
        val keytool = File(System.getProperty("java.home"), "bin/keytool").path
        val command = mutableListOf(
            keytool, "-genkeypair", "-alias", "desk", "-keyalg", "EC", "-groupname", "secp256r1",
            "-dname", "CN=$name", "-validity", "2", "-storetype", "PKCS12",
            "-keystore", store.path, "-storepass", "changeit", "-keypass", "changeit",
        )
        if (san != null) command += listOf("-ext", "SAN=$san")
        val process = ProcessBuilder(command).redirectErrorStream(true).start()
        val output = process.inputStream.bufferedReader().readText()
        assertTrue(process.waitFor(60, TimeUnit.SECONDS) && process.exitValue() == 0, output)
        val keys = KeyStore.getInstance("PKCS12").apply { store.inputStream().use { load(it, "changeit".toCharArray()) } }
        val managers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(keys, "changeit".toCharArray()) }
        val context = SSLContext.getInstance("TLS").apply { init(managers.keyManagers, null, null) }
        return SelfSigned(context, BootstrapPin.fingerprint(keys.getCertificate("desk") as X509Certificate))
    }

    private fun serve(cert: SelfSigned, block: (MockWebServer) -> Unit) {
        val server = MockWebServer()
        server.useHttps(cert.context.socketFactory, false)
        repeat(4) { server.enqueue(MockResponse().setBody("ok")) }
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            block(server)
        } finally {
            server.shutdown()
        }
    }

    private fun client(hosts: Set<String>, pin: String): OkHttpClient =
        BootstrapPin.apply(OkHttpClient.Builder().retryOnConnectionFailure(false), hosts, pin).build()

    private fun OkHttpClient.get(server: MockWebServer): String {
        // Use the IP literal, as the default server does.
        val url = server.url("/v1/auth/options").newBuilder().host("127.0.0.1").build()
        return newCall(Request.Builder().url(url).build()).execute().use { it.body!!.string() }
    }

    @Test
    fun `the pinned certificate is accepted for a pinned host`() {
        val cert = selfSigned("bootstrap", "ip:127.0.0.1")
        serve(cert) { server -> assertEquals("ok", client(setOf("127.0.0.1"), cert.fingerprint).get(server)) }
    }

    @Test
    fun `a pinned certificate without a matching name is still accepted for a pinned host`() {
        val cert = selfSigned("no-san", null)
        serve(cert) { server -> assertEquals("ok", client(setOf("127.0.0.1"), cert.fingerprint).get(server)) }
    }

    @Test
    fun `other certificates and other hosts get normal validation`() {
        val cert = selfSigned("bootstrap", "ip:127.0.0.1")
        serve(cert) { server ->
            // Same host, a different pin: the self-signed certificate is not trusted.
            assertFailsWith<IOException> { client(setOf("127.0.0.1"), "0".repeat(64)).get(server) }
            // The right pin, but the host is not one of the pinned hosts.
            assertFailsWith<IOException> { client(setOf("remote.example.com"), cert.fingerprint).get(server) }
            // The default client does not trust an arbitrary self-signed certificate either.
            assertFailsWith<IOException> { defaultHttpClient().get(server) }
        }
    }

    @Test
    fun `pin values mirror the desktop default server`() {
        assertTrue("183.195.251.174" in BootstrapPin.HOSTS)
        assertTrue(Regex("^[0-9a-f]{64}$").matches(BootstrapPin.CERT_SHA256))
    }
}
