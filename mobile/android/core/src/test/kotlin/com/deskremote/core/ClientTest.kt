package com.deskremote.core

import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.jupiter.api.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ClientTest {
    @Test
    fun `server url validation`() {
        assertEquals("https://desk.example.com/", ServerUrl.require("desk.example.com").toString())
        assertEquals("https://desk.example.com/remote/", ServerUrl.require(" https://desk.example.com/remote/ ").toString())
        assertEquals("http://10.0.2.2:8787/", ServerUrl.require("http://10.0.2.2:8787").toString())
        assertEquals("http://localhost:8787/", ServerUrl.require("http://localhost:8787").toString())
        assertIs<ServerUrl.Result.Invalid>(ServerUrl.parse("http://desk.example.com"))
        assertIs<ServerUrl.Result.Invalid>(ServerUrl.parse(""))
        assertIs<ServerUrl.Result.Invalid>(ServerUrl.parse("https://a:b@desk.example.com"))
        assertIs<ServerUrl.Result.Invalid>(ServerUrl.parse("https://desk.example.com/?x=1"))
    }

    @Test
    fun `sign in keeps the cookie and sends csrf to provision the mobile controller`() {
        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.path) {
                "/v1/auth/direct/login" -> json(200, """{"csrf":"csrf-123","restricted":false,
                    "user":{"id":"u1","email":"a@example.com","name":"A","role":"member"},
                    "organization":{"id":"o1","name":"Acme","slug":"acme"},"controller":null,"hostEnrollment":null}""")
                    .addHeader("Set-Cookie", "desk_session=s3cr3t_session_value_abcdefghijklmnop; Path=/; HttpOnly; SameSite=Strict")
                "/v1/me/mobile-controller" ->
                    if (request.getHeader("Cookie")?.contains("desk_session=s3cr3t") == true && request.getHeader("x-desk-csrf") == "csrf-123") {
                        json(200, """{"id":"c1","name":"移动端 Web 控制端","key":"$KEY"}""")
                    } else json(403, """{"code":"CSRF_FAILED","message":"请求校验失败"}""")
                else -> json(404, """{"code":"NOT_FOUND","message":"x"}""")
            }
        }
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            val client = AccountClient(server.url("/"), testClient())
            val login = client.login(DirectLoginRequest(account = "a@example.com", password = "pw"))
            assertEquals("acme", login.organization.slug)
            val installation = AccountClient.newInstallationId()
            assertTrue(AccountClient.INSTALLATION_ID.matches(installation))
            val controller = client.provisionMobileController(installation, "  Pixel 8  ")
            assertEquals(KEY, controller.key)
            val loginBody = server.takeRequest().body.readUtf8()
            assertEquals("""{"account":"a@example.com","password":"pw"}""", loginBody)
            val provision = server.takeRequest()
            assertEquals("POST /v1/me/mobile-controller", "${provision.method} ${provision.path}")
            assertTrue(provision.getHeader("Content-Type")!!.startsWith("application/json"))
            assertEquals("""{"installationId":"$installation","deviceName":"Pixel 8"}""", provision.body.readUtf8())
            assertFailsWith<IllegalArgumentException> { client.provisionMobileController("bad id!") }
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `login errors surface code and organizations`() {
        val server = MockWebServer()
        server.enqueue(json(401, """{"code":"TOTP_REQUIRED","message":"请输入两步验证码"}"""))
        server.enqueue(json(409, """{"code":"MULTIPLE_ORGANIZATIONS","message":"请选择","organizations":[{"slug":"a","name":"A"}]}"""))
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            val client = AccountClient(server.url("/"), testClient())
            val totp = assertFailsWith<DeskApiException> { client.login(DirectLoginRequest("13800000000", password = "x")) }
            assertEquals(DeskApiException.TOTP_REQUIRED, totp.code)
            assertEquals("请输入两步验证码", totp.message)
            val orgs = assertFailsWith<DeskApiException> { client.login(DirectLoginRequest("13800000000", password = "x", totp = "123456")) }
            assertEquals("a", orgs.organizations.single().slug)
            assertFailsWith<IllegalStateException> { client.provisionMobileController() }
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `controller api sends bearer and correct routes`() {
        val server = MockWebServer()
        server.enqueue(json(200, """{"lease":"$LEASE","state":"pending","displayIndex":0,"displays":[],"capabilities":{}}"""))
        server.enqueue(json(200, """{"ok":true,"controls":{"privacyScreen":true,"blockInput":false,"lockOnEnd":false}}"""))
        server.enqueue(json(200, """{"ok":true}"""))
        server.enqueue(json(409, """{"code":"PAIRING_NOT_PENDING","message":"当前会话没有待完成的配对"}"""))
        server.enqueue(json(200, """{"ok":true}"""))
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            val api = server.api()
            val s = api.directSession("123456789", "Abcdefgh_123")
            assertTrue(s.isPending)
            assertNull(s.stream)
            api.setControls(LEASE, ControlsUpdate(privacyScreen = true))
            api.submitPairingPin(LEASE, "0042")
            val error = assertFailsWith<DeskApiException> { api.submitPairingPin(LEASE, "1234") }
            assertEquals(DeskApiException.PAIRING_NOT_PENDING, error.code)
            api.renew(LEASE)

            val r1 = server.takeRequest()
            assertEquals("POST /v1/direct-session", "${r1.method} ${r1.path}")
            assertEquals("Bearer $KEY", r1.getHeader("Authorization"))
            assertEquals("""{"code":"123456789","passwordHash":"428f16c89e37b3d14c39c5009a31be975efe70110387f9245cdcdf83df762afd"}""", r1.body.readUtf8())
            val r2 = server.takeRequest()
            assertEquals("PUT /v1/sessions/$LEASE/controls", "${r2.method} ${r2.path}")
            assertEquals("""{"privacyScreen":true}""", r2.body.readUtf8())
            val r3 = server.takeRequest()
            assertEquals("PUT /v1/sessions/$LEASE/pairing-pin", "${r3.method} ${r3.path}")
            assertEquals("""{"pin":"0042"}""", r3.body.readUtf8())
            server.takeRequest()
            val r5 = server.takeRequest()
            assertEquals("PATCH /v1/sessions/$LEASE", "${r5.method} ${r5.path}")
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `base path prefix is preserved`() {
        val server = MockWebServer()
        server.enqueue(json(200, "[]"))
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            ControllerApi(server.url("/desk/"), KEY, testClient()).devices()
            assertEquals("/desk/v1/devices", server.takeRequest().path)
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `input validation`() {
        assertTrue(ControllerApi.DEVICE_CODE.matches("123456789"))
        assertTrue(!ControllerApi.DEVICE_CODE.matches("012345678"))
        assertTrue(ControllerApi.CONNECTION_PASSWORD.matches("Ab-_12345678"))
        assertTrue(!ControllerApi.CONNECTION_PASSWORD.matches("short"))
        // Windows hosts generate 8 characters; macOS hosts accept any 6–64 characters chosen by the user.
        assertTrue(ControllerApi.isValidConnectionPassword("aB3dE6gH"))
        assertTrue(ControllerApi.isValidConnectionPassword(" my pass phrase! "))
        assertTrue(ControllerApi.isValidConnectionPassword("x".repeat(64)))
        assertTrue(!ControllerApi.isValidConnectionPassword("x".repeat(65)))
        assertTrue(!ControllerApi.isValidConnectionPassword("  abc  "))
    }

    @Test
    fun `direct session accepts an 8 character password and hashes the trimmed value`() {
        val server = MockWebServer()
        server.enqueue(json(200, """{"lease":"$LEASE","state":"active","address":"100.64.0.2"}"""))
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            server.api().directSession("123456789", " aB3dE6gH ")
            val body = server.takeRequest().body.readUtf8()
            assertEquals("""{"code":"123456789","passwordHash":"${sha256("aB3dE6gH".toByteArray())}"}""", body)
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `ids that would change the route are refused before any request`() {
        val api = ControllerApi(okhttp3.HttpUrl.Builder().scheme("https").host("desk.example.com").build(), KEY, testClient())
        assertFailsWith<IllegalArgumentException> { api.session("../admin") }
        assertFailsWith<IllegalArgumentException> { api.switchDisplay("x?y=1", 0) }
        assertFailsWith<IllegalArgumentException> { api.submitPairingPin("a/b", "1234") }
        assertFailsWith<IllegalArgumentException> { api.directSession("123456789", "abc") }
    }

    @Test
    fun `lease renewal is bounded by a whole-call timeout`() {
        val server = MockWebServer()
        // The request is read but never answered: with a 30 s read timeout only the call timeout ends this early.
        server.enqueue(MockResponse().setSocketPolicy(okhttp3.mockwebserver.SocketPolicy.NO_RESPONSE))
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            val client = OkHttpClient.Builder().retryOnConnectionFailure(false).readTimeout(30, java.util.concurrent.TimeUnit.SECONDS).build()
            val api = ControllerApi(server.url("/"), KEY, client, controlCallTimeoutMs = 500)
            val started = System.nanoTime()
            assertFailsWith<java.io.IOException> { api.renew(LEASE) }
            val elapsedMs = (System.nanoTime() - started) / 1_000_000
            assertTrue(elapsedMs < 5_000, "renew took $elapsedMs ms")
        } finally {
            server.shutdown()
        }
    }
}
