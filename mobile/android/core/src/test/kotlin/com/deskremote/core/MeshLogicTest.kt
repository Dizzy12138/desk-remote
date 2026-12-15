package com.deskremote.core

import kotlinx.coroutines.test.runTest
import org.junit.jupiter.api.Test
import java.net.InetAddress
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class MeshLogicTest {
    private val tag = "tag:desk-controller-1"

    private fun running(tags: List<String> = listOf(tag), tunnel: Boolean = true, address: String? = "100.64.0.9", error: String? = null) =
        MeshNodeStatus("Running", address = address, tags = tags, tunnel = tunnel, error = error)

    @Test
    fun `enrollment steps follow the node state`() {
        assertEquals(MeshStep.NeedsKey, MeshEnrollment.next(MeshNodeStatus("NeedsLogin"), tag))
        assertEquals(MeshStep.Resume, MeshEnrollment.next(MeshNodeStatus("Stopped"), tag))
        assertEquals(MeshStep.Wait, MeshEnrollment.next(MeshNodeStatus("NoState"), tag))
        assertEquals(MeshStep.Wait, MeshEnrollment.next(MeshNodeStatus("Starting"), tag))
        assertIs<MeshStep.Failed>(MeshEnrollment.next(MeshNodeStatus("NeedsMachineAuth"), tag))
        assertEquals(MeshStep.Failed("stopped by user"), MeshEnrollment.next(MeshNodeStatus("Off", error = "stopped by user"), tag))
        assertEquals(MeshStep.Ready("100.64.0.9"), MeshEnrollment.next(running(), tag))
    }

    @Test
    fun `running is ready only with the VPN interface and an address`() {
        assertEquals(MeshStep.Wait, MeshEnrollment.next(running(tunnel = false), tag))
        assertEquals(MeshStep.Wait, MeshEnrollment.next(running(address = null), tag))
        assertEquals(MeshStep.Failed("VPN: not prepared"), MeshEnrollment.next(running(tunnel = false, error = "VPN: not prepared"), tag))
    }

    @Test
    fun `a node of another controller is discarded, an untagged node is kept`() {
        assertEquals(MeshStep.WrongIdentity, MeshEnrollment.next(running(tags = listOf("tag:desk-controller-2")), tag))
        assertEquals(MeshStep.Ready("100.64.0.9"), MeshEnrollment.next(running(tags = emptyList()), tag))
        assertEquals(MeshStep.Ready("100.64.0.9"), MeshEnrollment.next(running(tags = listOf("tag:other", tag)), tag))
        assertEquals(MeshStep.Ready("100.64.0.9"), MeshEnrollment.next(running(tags = listOf("tag:x")), ""))
    }

    @Test
    fun `node state is reused only for the same login server and tag`() {
        val stored = MeshEnrollment.identity("https://mesh.example.com/", tag)
        assertTrue(MeshEnrollment.reusable(stored, "https://mesh.example.com", tag))
        assertTrue(MeshEnrollment.reusable("$stored\n", "https://mesh.example.com/", tag))
        assertFalse(MeshEnrollment.reusable(stored, "https://mesh.example.com", "tag:desk-controller-2"))
        assertFalse(MeshEnrollment.reusable(stored, "https://other.example.com", tag))
        assertFalse(MeshEnrollment.reusable(null, "https://mesh.example.com", tag))
    }

    @Test
    fun `hostname is a valid DNS label`() {
        assertEquals("desk-android-pixel-8-pro", MeshEnrollment.hostname("Pixel 8 Pro"))
        assertEquals("desk-android-phone", MeshEnrollment.hostname("  "))
        assertEquals("desk-android-sm-s9180", MeshEnrollment.hostname("SM-S9180"))
        val long = MeshEnrollment.hostname("x".repeat(100))
        assertEquals(63, long.length)
        assertTrue(long.matches(Regex("^[a-z0-9-]+$")) && !long.endsWith("-"))
    }

    @Test
    fun `ping verdicts`() {
        assertEquals(PathVerdict.Direct(StreamPath.DIRECT, 7.0), MeshPath.verdict(MeshPing(true, "203.0.113.9:41641", latencyMs = 7.0)))
        assertEquals(PathVerdict.Direct(StreamPath.LOCAL, 2.0), MeshPath.verdict(MeshPing(true, "192.168.1.22:41641", latencyMs = 2.0)))
        assertEquals(PathVerdict.Direct(StreamPath.LOCAL, null), MeshPath.verdict(MeshPing(true, "[fe80::1]:41641", latencyMs = -1.0)))
        assertEquals(PathVerdict.Direct(StreamPath.LOCAL, 3.0), MeshPath.verdict(MeshPing(true, "[fd00::5]:41641", latencyMs = 3.0)))
        assertEquals(PathVerdict.Direct(StreamPath.DIRECT, 9.0), MeshPath.verdict(MeshPing(true, "[2001:db8::1]:4189", latencyMs = 9.0)))
        assertEquals(PathVerdict.Relayed("DERP(sha)"), MeshPath.verdict(MeshPing(false, relay = "DERP(sha)", error = "relayed pong")))
        // A relay always wins, even with a (contradictory) direct flag.
        assertEquals(PathVerdict.Relayed("peer-relay(x)"), MeshPath.verdict(MeshPing(true, "203.0.113.9:41641", relay = "peer-relay(x)")))
        assertEquals(PathVerdict.Unknown("timeout"), MeshPath.verdict(MeshPing(false, error = "timeout")))
        // Direct needs a numeric, non-zero endpoint.
        assertIs<PathVerdict.Unknown>(MeshPath.verdict(MeshPing(true, "0.0.0.0:1")))
        assertIs<PathVerdict.Unknown>(MeshPath.verdict(MeshPing(true, "203.0.113.9:0")))
        assertIs<PathVerdict.Unknown>(MeshPath.verdict(MeshPing(true, "host.example:41641")))
        assertIs<PathVerdict.Unknown>(MeshPath.verdict(MeshPing(true, null)))
    }

    @Test
    fun `endpoint hosts are parsed without DNS`() {
        assertEquals(InetAddress.getByName("203.0.113.9"), MeshPath.endpointHost("203.0.113.9:41641"))
        assertEquals(InetAddress.getByName("2001:db8::1"), MeshPath.endpointHost("[2001:db8::1]:41641"))
        assertNull(MeshPath.endpointHost("2001:db8::1"))
        assertNull(MeshPath.endpointHost("999.1.1.1:5"))
        assertNull(MeshPath.endpointHost("example.com:443"))
        assertNull(MeshPath.endpointHost("[::]:5"))
    }

    @Test
    fun `awaiting a direct path retries timeouts and stops on a relay`() = runTest {
        var calls = 0
        val direct = MeshPath.awaitDirect(attempts = 5) {
            calls += 1
            if (calls < 3) MeshPing(false, error = "timeout") else MeshPing(true, "203.0.113.9:41641", latencyMs = 5.0)
        }
        assertEquals(PathVerdict.Direct(StreamPath.DIRECT, 5.0), direct)
        assertEquals(3, calls)

        calls = 0
        val relayed = MeshPath.awaitDirect(attempts = 5) {
            calls += 1
            MeshPing(false, relay = "DERP(sha)")
        }
        assertIs<PathVerdict.Relayed>(relayed)
        assertEquals(1, calls)

        calls = 0
        val unknown = MeshPath.awaitDirect(attempts = 4) {
            calls += 1
            MeshPing(false, error = "timeout")
        }
        assertEquals(PathVerdict.Unknown("timeout"), unknown)
        assertEquals(4, calls)
    }

    @Test
    fun `interface list format`() {
        val text = MeshInterfaces.format(
            listOf(
                MeshInterfaces.Entry("wlan0", 30, 1500, up = true, loopback = false, multicast = true, pointToPoint = false,
                    addresses = listOf(InetAddress.getByName("192.168.1.23") to 24, InetAddress.getByName("2001:db8::5") to 64)),
                MeshInterfaces.Entry("rmnet0", 12, -1, up = false, loopback = false, multicast = false, pointToPoint = false, addresses = emptyList()),
                MeshInterfaces.Entry("bad name", 3, 1500, up = true, loopback = false, multicast = false, pointToPoint = false, addresses = emptyList()),
            ),
        )
        assertEquals("wlan0 30 1500 up,multicast 192.168.1.23/24 2001:db8:0:0:0:0:0:5/64\nrmnet0 12 0 -", text)
        // The JVM running the tests can list its own interfaces in the same format.
        MeshInterfaces.current().lines().filter { it.isNotBlank() }.forEach { line ->
            assertTrue(line.split(' ').size >= 4, line)
        }
    }

    @Test
    fun `network choice prefers validated unmetered physical networks`() {
        fun c(name: String, validated: Boolean = true, dns: Boolean = true, unmetered: Boolean = true, vpn: Boolean = false, internet: Boolean = true) =
            MeshNetworks.Candidate(name, internet, !vpn, validated, dns, unmetered)
        assertEquals("wifi", MeshNetworks.pick(listOf(c("cell", unmetered = false), c("wifi"))))
        assertEquals("cell", MeshNetworks.pick(listOf(c("cell", unmetered = false), c("captive", validated = false))))
        assertEquals("cell", MeshNetworks.pick(listOf(c("vpn", vpn = true), c("cell", unmetered = false))))
        assertEquals("dns", MeshNetworks.pick(listOf(c("nodns", dns = false), c("dns", unmetered = false))))
        assertEquals("captive", MeshNetworks.pick(listOf(c("captive", validated = false), c("local", internet = false))))
        assertNull(MeshNetworks.pick(listOf(c("vpn", vpn = true), c("local", internet = false))))
        assertNull(MeshNetworks.pick(emptyList<MeshNetworks.Candidate<String>>()))
    }
}
