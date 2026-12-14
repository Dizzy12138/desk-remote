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
         "relay":{"tier":"","width":0,"height":0,"fps":0,"codec":"hevc","bitrateKbps":0},
         "ladder":{"direct":[
            {"tier":"2160p60","width":3840,"height":2160,"fps":60,"codec":"hevc","bitrateKbps":50000},
            {"tier":"1440p60","width":2560,"height":1440,"fps":60,"codec":"hevc","bitrateKbps":25000},
            {"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},
            {"tier":"1080p30","width":1920,"height":1080,"fps":30,"codec":"hevc","bitrateKbps":6000}],
          "relay":[]}}
    """.trimIndent()

    /** `directCapabilities` of server/src/services/sessions.mjs plus the file-transfer policy. */
    private val caps = """{"directOnly":true,"relayAllowed":false,"clipboard":false,"resumableUpload":false,
        "privacyScreen":false,"blockInput":false,"remoteLock":false,"lockOnEnd":false,"fileTransfer":true,"maxFileTransferMb":2048}"""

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
        assertTrue(s.capabilities.directOnly)
        assertFalse(s.capabilities.relayAllowed)
        assertFalse(s.capabilities.clipboard)
        assertFalse(s.capabilities.anyControl)
        assertTrue(s.capabilities.fileTransfer)
        assertEquals("DELL U2723QE", s.displays.single().name)
        assertEquals(4, s.stream!!.ladder.direct.size)
    }

    @Test
    fun `active session with controls and stream path`() {
        val s = DeskJson.decodeFromString(SessionState.serializer(), """
            {"lease":"$LEASE","state":"active","address":"100.64.0.7","pin":"0421","deviceID":"d1","displayIndex":1,
             "displays":[],"capabilities":$caps,"stream":$stream,
             "controls":{"privacyScreen":true,"blockInput":false,"lockOnEnd":true},"streamPath":"direct","futureField":42}
        """)
        assertTrue(s.isActive)
        assertEquals("100.64.0.7", s.address)
        assertEquals("0421", s.pin)
        assertEquals(Controls(privacyScreen = true, blockInput = false, lockOnEnd = true), s.controls)
        assertEquals(StreamPath.DIRECT, StreamPath.fromWire(s.streamPath))
        assertEquals(StreamPath.LOCAL, StreamPath.fromWire("local"))
        // A legacy relay lease never maps to a path the app could report back.
        assertNull(StreamPath.fromWire("relay"))
        assertEquals(50000, s.stream!!.direct.bitrateKbps)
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
    fun `controls result and stream report`() {
        val controls = DeskJson.decodeFromString(ControlsResult.serializer(),
            """{"ok":true,"controls":{"privacyScreen":true,"blockInput":true,"lockOnEnd":false}}""")
        assertTrue(controls.controls.blockInput)

        val report = DeskJson.decodeFromString(StreamReportResult.serializer(), """{"ok":true,"path":"direct",
            "profile":{"tier":"1080p60","width":1920,"height":1080,"fps":60,"codec":"hevc","bitrateKbps":12000},"stream":$stream}""")
        assertEquals("1080p60", report.profile.tier)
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
        assertEquals("服务暂时不可用，请稍后再试（错误码：HTTP_502）", gateway.message)
    }

    @Test
    fun `direct-only errors carry plain guidance`() {
        val direct = HttpCore.errorFrom(409, """{"code":"DIRECT_REQUIRED","message":"未能建立设备直连，当前会话已结束。请检查双方网络后重连。"}""")
        assertEquals(DeskApiException.DIRECT_REQUIRED, direct.code)
        assertTrue(direct.message!!.startsWith("未能建立设备直连，当前会话已结束。"))
        for (hint in listOf("在线", "手机热点", "UDP")) assertTrue(direct.message!!.contains(hint), hint)
        assertEquals("未能建立设备直连，当前会话已结束。请检查双方网络后重连。", direct.serverMessage)

        val bare = DeskApiException(409, DeskApiException.DIRECT_REQUIRED, "")
        assertTrue(bare.message!!.startsWith("未能建立设备直连"))

        val relay = HttpCore.errorFrom(410, """{"code":"RELAY_DISABLED","message":"仅支持设备直连，服务器不再中转文件或剪贴板。"}""")
        assertTrue(relay.message!!.contains("设备直连"))
        assertTrue(relay.message!!.contains("手机热点"))
        assertFalse(relay.message!!.contains("RELAY_DISABLED"))
    }

    @Test
    fun `raw status lines are never the whole message`() {
        for ((status, raw) in listOf(404 to "", 403 to "HTTP 403 (FORBIDDEN)", 500 to "请求失败（HTTP 500）", 418 to "  ")) {
            val error = DeskApiException(status, "SOME_CODE", raw)
            val text = error.message!!
            assertFalse(text.startsWith("HTTP "), text)
            assertFalse(text.startsWith("请求失败（HTTP"), text)
            assertTrue(text.contains("SOME_CODE"), text) // the code stays available for support, after plain text
        }
        assertEquals("登录已失效，请重新登录（错误码：UNAUTHORIZED）", HttpCore.errorFrom(401, "").message)
        // A real server message is kept as it is.
        assertEquals("设备码或连接密码错误", DeskApiException(401, "BAD_CODE", "设备码或连接密码错误").message)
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
