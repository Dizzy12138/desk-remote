package com.deskremote.core

import kotlinx.serialization.builtins.ListSerializer
import org.junit.jupiter.api.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Payloads mirror server/src/services/sessions.mjs, experience.mjs and stream.mjs. */
class JsonDecodingTest {
    private val stream = """
        {"quality":"auto","codec":"hevc","source":{"width":3840,"height":2160},
         "direct":{"tier":"2160p60","width":3840,"height":2160,"fps":60,"codec":"hevc","bitrateKbps":50000},
         "relay":{"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},
         "ladder":{"direct":[
            {"tier":"2160p60","width":3840,"height":2160,"fps":60,"codec":"hevc","bitrateKbps":50000},
            {"tier":"1440p60","width":2560,"height":1440,"fps":60,"codec":"hevc","bitrateKbps":25000},
            {"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},
            {"tier":"1080p30","width":1920,"height":1080,"fps":30,"codec":"hevc","bitrateKbps":6000}],
          "relay":[
            {"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},
            {"tier":"1080p30","width":1920,"height":1080,"fps":30,"codec":"hevc","bitrateKbps":6000}]}}
    """.trimIndent()

    private val caps = """{"clipboard":true,"fileTransfer":true,"maxFileTransferMb":2048,"privacyScreen":true,"remoteLock":false,"resumableUpload":true}"""

    @Test
    fun `pending session`() {
        val s = DeskJson.decodeFromString(SessionState.serializer(), """
            {"lease":"$LEASE","state":"pending","expires":1765000000000,"deviceID":"d1","displayIndex":0,
             "displays":[{"index":0,"name":"DELL U2723QE","width":3840,"height":2160,"primary":true}],
             "capabilities":$caps,"stream":$stream}
        """)
        assertTrue(s.isPending)
        assertEquals("d1", s.deviceId)
        assertNull(s.address)
        assertNull(s.controls)
        assertEquals(2048, s.capabilities.maxFileTransferMb)
        assertFalse(s.capabilities.remoteLock)
        assertEquals("DELL U2723QE", s.displays.single().name)
        assertEquals(4, s.stream!!.ladder.direct.size)
    }

    @Test
    fun `active session with controls and stream path`() {
        val s = DeskJson.decodeFromString(SessionState.serializer(), """
            {"lease":"$LEASE","state":"active","address":"100.64.0.7","pin":"0421","deviceID":"d1","displayIndex":1,
             "displays":[],"capabilities":$caps,"stream":$stream,
             "controls":{"privacyScreen":true,"blockInput":false,"lockOnEnd":true},"streamPath":"relay","futureField":42}
        """)
        assertTrue(s.isActive)
        assertEquals("100.64.0.7", s.address)
        assertEquals("0421", s.pin)
        assertEquals(Controls(privacyScreen = true, blockInput = false, lockOnEnd = true), s.controls)
        assertEquals(StreamPath.RELAY, StreamPath.fromWire(s.streamPath))
        assertEquals(12000, s.stream!!.relay.bitrateKbps)
    }

    @Test
    fun `active session without managed network has no pin, null stream path`() {
        val s = DeskJson.decodeFromString(SessionState.serializer(), """
            {"lease":"$LEASE","state":"active","address":"192.168.1.20","displayIndex":0,"displays":[],"capabilities":$caps,"stream":$stream,
             "controls":{"privacyScreen":false,"blockInput":false,"lockOnEnd":false},"streamPath":null}
        """)
        assertNull(s.pin)
        assertNull(s.streamPath)
    }

    @Test
    fun `devices list`() {
        val list = DeskJson.decodeFromString(ListSerializer(Device.serializer()), """
            [{"id":"d1","code":"123456789","name":"办公室电脑","lastSeen":1765000000000,"networkReady":true,"status":"ready",
              "statusDetail":null,"statusReason":null,"occupied":false,"unattended":true,"displays":[]},
             {"id":"d2","code":"987654321","name":"家里","lastSeen":null,"networkReady":false,"status":"offline",
              "statusDetail":"设备从未上线","statusReason":"never-seen","occupied":false,"unattended":false,"displays":[]}]
        """)
        assertTrue(list[0].isReady)
        assertTrue(list[0].unattended)
        assertFalse(list[1].isReady)
        assertEquals("never-seen", list[1].statusReason)
    }

    @Test
    fun `controls result, stream report and upload status`() {
        val controls = DeskJson.decodeFromString(ControlsResult.serializer(),
            """{"ok":true,"controls":{"privacyScreen":true,"blockInput":true,"lockOnEnd":false}}""")
        assertTrue(controls.controls.blockInput)

        val report = DeskJson.decodeFromString(StreamReportResult.serializer(), """{"ok":true,"path":"relay",
            "profile":{"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},"stream":$stream}""")
        assertEquals("1080p60", report.profile.tier)

        val done = DeskJson.decodeFromString(UploadStatus.serializer(), """{"id":"$UPLOAD_ID","name":"a.bin","size":10,
            "sha256":"ab","direction":"controller-to-host","createdAt":5,"offset":10,"complete":true}""")
        assertTrue(done.complete)
        val created = DeskJson.decodeFromString(UploadStatus.serializer(), """{"id":"$UPLOAD_ID","name":"a.bin","size":10,"offset":0,"chunkLimit":67108864}""")
        assertEquals(67_108_864, created.chunkLimit)
        assertFalse(created.complete)
    }

    @Test
    fun `controls update omits unset fields`() {
        assertEquals("""{"privacyScreen":true}""", DeskJson.encodeToString(ControlsUpdate.serializer(), ControlsUpdate(privacyScreen = true)))
        assertEquals("""{"path":"direct","latencyMs":7.0}""",
            DeskJson.encodeToString(StreamReport.serializer(), StreamReport("direct", latencyMs = 7.0)))
    }

    @Test
    fun `error bodies`() {
        val mismatch = HttpCore.errorFrom(409, """{"code":"UPLOAD_OFFSET_MISMATCH","message":"续传偏移量不一致","offset":4096}""")
        assertEquals(4096L, mismatch.offset)
        assertFalse(mismatch.isTransient)

        val orgs = HttpCore.errorFrom(409, """{"code":"MULTIPLE_ORGANIZATIONS","message":"请选择","organizations":[{"slug":"acme","name":"Acme"},{"slug":"u-1"}]}""")
        assertEquals(listOf(OrganizationChoice("acme", "Acme"), OrganizationChoice("u-1", "u-1")), orgs.organizations)

        val gateway = HttpCore.errorFrom(502, "<html>Bad gateway</html>")
        assertEquals("HTTP_502", gateway.code)
        assertTrue(gateway.isTransient)
    }

    @Test
    fun `network and account payloads`() {
        val ticket = DeskJson.decodeFromString(NetworkTicket.serializer(), """{"server":"https://hs.example.com","key":"hskey-abc"}""")
        assertEquals("hskey-abc", ticket.key)
        val login = DeskJson.decodeFromString(LoginResult.serializer(), """{"csrf":"c","restricted":false,
            "user":{"id":"u","email":null,"phone":"+8613800000000","name":"张三","role":"owner"},
            "organization":{"id":"o","name":"张三 的空间","slug":"u-ab12"},"controller":null,"hostEnrollment":null}""")
        assertEquals("张三", login.user.name)
        assertNull(login.user.email)
    }
}
